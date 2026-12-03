-- =====================================================================
--  Library Management Database (MySQL 8.0.16+)
--  Entities: users, authors, categories, books, book_copies, loans, fines
-- =====================================================================

DROP DATABASE IF EXISTS library_db;
CREATE DATABASE library_db CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE library_db;

-- ---------------------------------------------------------------------
-- 1. SCHEMA
-- ---------------------------------------------------------------------

CREATE TABLE users (
    user_id         INT UNSIGNED NOT NULL AUTO_INCREMENT,
    full_name       VARCHAR(100) NOT NULL,
    email           VARCHAR(150) NOT NULL,
    phone           VARCHAR(20),
    membership_type ENUM('standard', 'premium', 'staff') NOT NULL DEFAULT 'standard',
    max_loans       TINYINT UNSIGNED NOT NULL DEFAULT 3,
    status          ENUM('active', 'suspended', 'closed') NOT NULL DEFAULT 'active',
    joined_on       DATE NOT NULL DEFAULT (CURRENT_DATE),
    PRIMARY KEY (user_id),
    UNIQUE KEY uq_users_email (email),
    CONSTRAINT chk_users_max_loans CHECK (max_loans > 0)
) ENGINE=InnoDB;

CREATE TABLE authors (
    author_id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    full_name VARCHAR(100) NOT NULL,
    PRIMARY KEY (author_id),
    UNIQUE KEY uq_authors_name (full_name)
) ENGINE=InnoDB;

CREATE TABLE categories (
    category_id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(60) NOT NULL,
    PRIMARY KEY (category_id),
    UNIQUE KEY uq_categories_name (name)
) ENGINE=InnoDB;

-- A "book" is the title (catalog entry)...
CREATE TABLE books (
    book_id          INT UNSIGNED NOT NULL AUTO_INCREMENT,
    isbn             VARCHAR(17)  NOT NULL,
    title            VARCHAR(200) NOT NULL,
    publisher        VARCHAR(100),
    publication_year SMALLINT UNSIGNED,
    category_id      INT UNSIGNED,
    PRIMARY KEY (book_id),
    UNIQUE KEY uq_books_isbn (isbn),
    KEY idx_books_title (title),
    CONSTRAINT fk_books_category FOREIGN KEY (category_id)
        REFERENCES categories (category_id) ON DELETE SET NULL,
    CONSTRAINT chk_books_year CHECK (publication_year BETWEEN 1400 AND 2100)
) ENGINE=InnoDB;

-- Many-to-many: a book can have several authors, an author several books
CREATE TABLE book_authors (
    book_id   INT UNSIGNED NOT NULL,
    author_id INT UNSIGNED NOT NULL,
    PRIMARY KEY (book_id, author_id),
    CONSTRAINT fk_ba_book   FOREIGN KEY (book_id)   REFERENCES books (book_id)     ON DELETE CASCADE,
    CONSTRAINT fk_ba_author FOREIGN KEY (author_id) REFERENCES authors (author_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- ...and a "copy" is a physical item that can be lent out.
CREATE TABLE book_copies (
    copy_id        INT UNSIGNED NOT NULL AUTO_INCREMENT,
    book_id        INT UNSIGNED NOT NULL,
    barcode        VARCHAR(30)  NOT NULL,
    shelf_location VARCHAR(30),
    status         ENUM('available', 'on_loan', 'lost', 'damaged') NOT NULL DEFAULT 'available',
    PRIMARY KEY (copy_id),
    UNIQUE KEY uq_copies_barcode (barcode),
    KEY idx_copies_book (book_id),
    CONSTRAINT fk_copies_book FOREIGN KEY (book_id)
        REFERENCES books (book_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- Transactions: one row per issue; returned_at stays NULL until returned.
CREATE TABLE loans (
    loan_id     INT UNSIGNED NOT NULL AUTO_INCREMENT,
    copy_id     INT UNSIGNED NOT NULL,
    user_id     INT UNSIGNED NOT NULL,
    issued_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    due_at      DATETIME NOT NULL,
    returned_at DATETIME NULL,
    renewals    TINYINT UNSIGNED NOT NULL DEFAULT 0,

    -- MySQL has no partial indexes, so this generated column holds copy_id
    -- while the loan is open and NULL once returned. A UNIQUE index on it
    -- guarantees a copy can never have two open loans (NULLs are ignored
    -- by unique indexes, so any number of closed loans is fine).
    open_copy_id INT UNSIGNED
        GENERATED ALWAYS AS (IF(returned_at IS NULL, copy_id, NULL)) STORED,

    PRIMARY KEY (loan_id),
    UNIQUE KEY uq_loans_one_open_per_copy (open_copy_id),
    KEY idx_loans_user (user_id, returned_at),
    KEY idx_loans_due  (returned_at, due_at),
    KEY idx_loans_copy (copy_id),
    CONSTRAINT fk_loans_copy FOREIGN KEY (copy_id) REFERENCES book_copies (copy_id) ON DELETE RESTRICT,
    CONSTRAINT fk_loans_user FOREIGN KEY (user_id) REFERENCES users (user_id)       ON DELETE RESTRICT,
    CONSTRAINT chk_loans_due      CHECK (due_at > issued_at),
    CONSTRAINT chk_loans_returned CHECK (returned_at IS NULL OR returned_at >= issued_at)
) ENGINE=InnoDB;

-- Late fees generated when an overdue loan is returned
CREATE TABLE fines (
    fine_id    INT UNSIGNED NOT NULL AUTO_INCREMENT,
    loan_id    INT UNSIGNED NOT NULL,
    amount     DECIMAL(8,2) NOT NULL,
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    paid_at    DATETIME NULL,
    PRIMARY KEY (fine_id),
    UNIQUE KEY uq_fines_loan (loan_id),
    CONSTRAINT fk_fines_loan FOREIGN KEY (loan_id) REFERENCES loans (loan_id) ON DELETE CASCADE,
    CONSTRAINT chk_fines_amount CHECK (amount > 0)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 2. STORED PROCEDURES (issue / return / renew)
--    In the mysql CLI / Workbench, DELIMITER lets the body contain ';'
-- ---------------------------------------------------------------------

DELIMITER $$

-- ISSUE a copy to a user. Returns the new loan id in p_loan_id.
CREATE PROCEDURE issue_book(
    IN  p_copy_id INT UNSIGNED,
    IN  p_user_id INT UNSIGNED,
    IN  p_days    INT,
    OUT p_loan_id INT UNSIGNED
)
BEGIN
    DECLARE v_copy_status VARCHAR(10) DEFAULT NULL;
    DECLARE v_user_status VARCHAR(10) DEFAULT NULL;
    DECLARE v_max_loans   INT DEFAULT NULL;
    DECLARE v_open_loans  INT DEFAULT 0;
    DECLARE v_unpaid      DECIMAL(10,2) DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- Lock the copy row so two staff members can't issue it simultaneously
    SELECT status INTO v_copy_status
    FROM book_copies WHERE copy_id = p_copy_id FOR UPDATE;

    IF v_copy_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Copy does not exist';
    END IF;
    IF v_copy_status <> 'available' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Copy is not available';
    END IF;

    SELECT status, max_loans INTO v_user_status, v_max_loans
    FROM users WHERE user_id = p_user_id FOR UPDATE;

    IF v_user_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'User does not exist';
    END IF;
    IF v_user_status <> 'active' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'User account is not active';
    END IF;

    SELECT COUNT(*) INTO v_open_loans
    FROM loans WHERE user_id = p_user_id AND returned_at IS NULL;
    IF v_open_loans >= v_max_loans THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'User has reached the loan limit';
    END IF;

    SELECT COALESCE(SUM(f.amount), 0) INTO v_unpaid
    FROM fines f JOIN loans l ON l.loan_id = f.loan_id
    WHERE l.user_id = p_user_id AND f.paid_at IS NULL;
    IF v_unpaid >= 10 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'User has $10 or more in unpaid fines';
    END IF;

    INSERT INTO loans (copy_id, user_id, issued_at, due_at)
    VALUES (p_copy_id, p_user_id, NOW(), DATE_ADD(NOW(), INTERVAL p_days DAY));

    SET p_loan_id = LAST_INSERT_ID();

    UPDATE book_copies SET status = 'on_loan' WHERE copy_id = p_copy_id;

    COMMIT;
END$$

-- RETURN a copy. Creates a fine (p_daily_fine per started day) if late.
-- p_new_status: 'available', 'damaged' or 'lost'. Fine amount in p_fine.
CREATE PROCEDURE return_book(
    IN  p_copy_id    INT UNSIGNED,
    IN  p_new_status VARCHAR(10),
    IN  p_daily_fine DECIMAL(6,2),
    OUT p_fine       DECIMAL(8,2)
)
BEGIN
    DECLARE v_loan_id   INT UNSIGNED DEFAULT NULL;
    DECLARE v_due_at    DATETIME DEFAULT NULL;
    DECLARE v_now       DATETIME DEFAULT NOW();
    DECLARE v_days_late INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_new_status NOT IN ('available', 'damaged', 'lost') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid status for returned copy';
    END IF;

    SET p_fine = 0;

    START TRANSACTION;

    SELECT loan_id, due_at INTO v_loan_id, v_due_at
    FROM loans WHERE copy_id = p_copy_id AND returned_at IS NULL FOR UPDATE;

    IF v_loan_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Copy has no open loan';
    END IF;

    UPDATE loans SET returned_at = v_now WHERE loan_id = v_loan_id;
    UPDATE book_copies SET status = p_new_status WHERE copy_id = p_copy_id;

    IF v_now > v_due_at THEN
        SET v_days_late = CEIL(TIMESTAMPDIFF(SECOND, v_due_at, v_now) / 86400);
        SET p_fine = v_days_late * p_daily_fine;
        INSERT INTO fines (loan_id, amount) VALUES (v_loan_id, p_fine);
    END IF;

    COMMIT;
END$$

-- RENEW an open loan (max 2 renewals, not allowed once overdue)
CREATE PROCEDURE renew_book(
    IN  p_loan_id INT UNSIGNED,
    IN  p_days    INT,
    OUT p_new_due DATETIME
)
BEGIN
    DECLARE v_due_at   DATETIME DEFAULT NULL;
    DECLARE v_renewals INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT due_at, renewals INTO v_due_at, v_renewals
    FROM loans WHERE loan_id = p_loan_id AND returned_at IS NULL FOR UPDATE;

    IF v_due_at IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Loan is not open';
    END IF;
    IF v_renewals >= 2 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Renewal limit reached';
    END IF;
    IF v_due_at < NOW() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Loan is overdue and cannot be renewed';
    END IF;

    SET p_new_due = DATE_ADD(v_due_at, INTERVAL p_days DAY);

    UPDATE loans
    SET due_at = p_new_due, renewals = renewals + 1
    WHERE loan_id = p_loan_id;

    COMMIT;
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- 3. REPORTING VIEWS
-- ---------------------------------------------------------------------

-- Everything currently checked out
CREATE VIEW v_active_loans AS
SELECT l.loan_id, u.user_id, u.full_name, u.email,
       b.title, bc.barcode, l.issued_at, l.due_at,
       (l.due_at < NOW()) AS is_overdue
FROM loans l
JOIN users       u  ON u.user_id  = l.user_id
JOIN book_copies bc ON bc.copy_id = l.copy_id
JOIN books       b  ON b.book_id  = bc.book_id
WHERE l.returned_at IS NULL;

-- Overdue loans with days late and the fine accrued so far ($0.50/day)
CREATE VIEW v_overdue_loans AS
SELECT loan_id, user_id, full_name, email, title, barcode, due_at,
       CEIL(TIMESTAMPDIFF(SECOND, due_at, NOW()) / 86400)        AS days_overdue,
       CEIL(TIMESTAMPDIFF(SECOND, due_at, NOW()) / 86400) * 0.50 AS fine_so_far
FROM v_active_loans
WHERE is_overdue = 1;

-- Copies available vs. total for every title
CREATE VIEW v_book_availability AS
SELECT b.book_id, b.isbn, b.title,
       COUNT(bc.copy_id)                                        AS total_copies,
       COALESCE(SUM(bc.status = 'available'), 0)                AS available_copies,
       COALESCE(SUM(bc.status = 'on_loan'), 0)                  AS on_loan
FROM books b
LEFT JOIN book_copies bc ON bc.book_id = b.book_id
GROUP BY b.book_id, b.isbn, b.title;

-- ---------------------------------------------------------------------
-- 4. SAMPLE DATA
-- ---------------------------------------------------------------------

INSERT INTO users (full_name, email, phone, membership_type, max_loans) VALUES
    ('Alice Johnson', 'alice@example.com', '555-0101', 'standard', 3),
    ('Bob Smith',     'bob@example.com',   '555-0102', 'premium',  5),
    ('Carol Lee',     'carol@example.com', '555-0103', 'standard', 3);

INSERT INTO categories (name) VALUES ('Fiction'), ('Science'), ('Technology');

INSERT INTO authors (full_name) VALUES
    ('George Orwell'), ('Carl Sagan'), ('Abraham Silberschatz'),
    ('Henry F. Korth'), ('S. Sudarshan');

INSERT INTO books (isbn, title, publisher, publication_year, category_id) VALUES
    ('978-0451524935', '1984', 'Signet Classic', 1949,
        (SELECT category_id FROM categories WHERE name = 'Fiction')),
    ('978-0345539434', 'Cosmos', 'Ballantine', 1980,
        (SELECT category_id FROM categories WHERE name = 'Science')),
    ('978-0078022159', 'Database System Concepts', 'McGraw-Hill', 2019,
        (SELECT category_id FROM categories WHERE name = 'Technology'));

INSERT INTO book_authors (book_id, author_id)
SELECT b.book_id, a.author_id
FROM (
    SELECT '1984' AS title, 'George Orwell' AS author
    UNION ALL SELECT 'Cosmos', 'Carl Sagan'
    UNION ALL SELECT 'Database System Concepts', 'Abraham Silberschatz'
    UNION ALL SELECT 'Database System Concepts', 'Henry F. Korth'
    UNION ALL SELECT 'Database System Concepts', 'S. Sudarshan'
) AS v
JOIN books   b ON b.title     = v.title
JOIN authors a ON a.full_name = v.author;

-- 2 copies of each title -> copy_ids 1-2 (1984), 3-4 (Cosmos), 5-6 (DB Concepts)
INSERT INTO book_copies (book_id, barcode, shelf_location)
SELECT b.book_id, CONCAT('BC-', b.book_id, '-', n.n), CONCAT('Shelf ', b.book_id)
FROM books b
CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) AS n
ORDER BY b.book_id, n.n;

-- ---------------------------------------------------------------------
-- 5. USAGE EXAMPLES
-- ---------------------------------------------------------------------

-- Issue copy 1 to Alice for 14 days, copy 3 to Bob for 7 days
CALL issue_book(1, 1, 14, @loan_alice);
CALL issue_book(3, 2, 7,  @loan_bob);
SELECT @loan_alice AS alice_loan, @loan_bob AS bob_loan;

-- Renew Alice's loan by 14 days
CALL renew_book(@loan_alice, 14, @new_due);
SELECT @new_due AS new_due_date;

-- Return copy 1 (on time, $0.50/day late fee, mark as available)
CALL return_book(1, 'available', 0.50, @fine);
SELECT @fine AS fine_charged;

-- Try to issue an already-issued copy -> error 1644: Copy is not available
-- CALL issue_book(3, 3, 14, @x);

-- Simulate an overdue loan for Carol, then return it to generate a fine
INSERT INTO loans (copy_id, user_id, issued_at, due_at)
VALUES (5, 3,
        DATE_SUB(NOW(), INTERVAL 20 DAY),
        DATE_SUB(NOW(), INTERVAL 6 DAY));
UPDATE book_copies SET status = 'on_loan' WHERE copy_id = 5;

SELECT * FROM v_overdue_loans;                 -- Carol: 6 days overdue
CALL return_book(5, 'available', 0.50, @fine); -- fine = 3.00
SELECT @fine AS fine_charged;

-- ---------------------------------------------------------------------
-- 6. TRACKING QUERIES
-- ---------------------------------------------------------------------

-- a) Who currently has which book?
SELECT * FROM v_active_loans ORDER BY due_at;

-- b) Overdue books and who to contact
SELECT full_name, email, title, days_overdue, fine_so_far
FROM v_overdue_loans
ORDER BY days_overdue DESC;

-- c) Is a title available right now? (default collation is case-insensitive)
SELECT title, available_copies, total_copies
FROM v_book_availability
WHERE title LIKE '%database%';

-- d) Full borrowing history for one user
SELECT b.title, l.issued_at, l.due_at, l.returned_at,
       CASE WHEN l.returned_at IS NULL    THEN 'open'
            WHEN l.returned_at > l.due_at THEN 'returned late'
            ELSE 'returned on time' END AS outcome
FROM loans l
JOIN book_copies bc ON bc.copy_id = l.copy_id
JOIN books b        ON b.book_id  = bc.book_id
WHERE l.user_id = 1
ORDER BY l.issued_at DESC;

-- e) Loan history of a specific physical copy (e.g. damage disputes)
SELECT u.full_name, l.issued_at, l.returned_at
FROM loans l
JOIN users u ON u.user_id = l.user_id
WHERE l.copy_id = 3
ORDER BY l.issued_at;

-- f) Books due within the next 3 days (reminder emails)
SELECT full_name, email, title, due_at
FROM v_active_loans
WHERE due_at BETWEEN NOW() AND DATE_ADD(NOW(), INTERVAL 3 DAY);

-- g) Most borrowed titles
SELECT b.title, COUNT(*) AS times_borrowed
FROM loans l
JOIN book_copies bc ON bc.copy_id = l.copy_id
JOIN books b        ON b.book_id  = bc.book_id
GROUP BY b.book_id, b.title
ORDER BY times_borrowed DESC
LIMIT 10;

-- h) Outstanding fines per user
SELECT u.user_id, u.full_name, SUM(f.amount) AS unpaid_total
FROM fines f
JOIN loans l ON l.loan_id = f.loan_id
JOIN users u ON u.user_id = l.user_id
WHERE f.paid_at IS NULL
GROUP BY u.user_id, u.full_name
ORDER BY unpaid_total DESC;

-- i) Books with their authors
SELECT b.title,
       GROUP_CONCAT(a.full_name ORDER BY a.full_name SEPARATOR ', ') AS authors
FROM books b
JOIN book_authors ba ON ba.book_id  = b.book_id
JOIN authors a       ON a.author_id = ba.author_id
GROUP BY b.book_id, b.title;

-- j) Mark a fine as paid
UPDATE fines SET paid_at = NOW() WHERE loan_id = 3 AND paid_at IS NULL;
