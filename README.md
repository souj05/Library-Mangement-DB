# Library Management Database (MySQL)

A relational database for managing **books, users and loan transactions** in a library. It handles issuing, returning and renewing books, and tracks availability, overdue items and late fines.

## Features

- Separate **book titles** from **physical copies**, so one title can have many copies
- **Issue**, **return** and **renew** books through stored procedures
- Rules enforced by the database: loan limits per user, no double-issuing of a copy, renewal limits, blocking users with large unpaid fines
- **Automatic late fines** ($0.50 per day by default) when an overdue book is returned
- Ready-made **views** for active loans, overdue loans and book availability
- Sample data and example tracking queries included

## Database Design

```mermaid
erDiagram
    USERS ||--o{ LOANS : borrows
    BOOK_COPIES ||--o{ LOANS : "is lent in"
    BOOKS ||--o{ BOOK_COPIES : "has copies"
    CATEGORIES ||--o{ BOOKS : classifies
    BOOKS ||--o{ BOOK_AUTHORS : "written by"
    AUTHORS ||--o{ BOOK_AUTHORS : writes
    LOANS ||--o| FINES : "may incur"
```

| Table | Purpose |
|-------|---------|
| `users` | Library members, with membership type, loan limit and status |
| `authors` | Book authors |
| `categories` | Book categories (Fiction, Science, ...) |
| `books` | Catalog entries: ISBN, title, publisher, year |
| `book_authors` | Many-to-many link between books and authors |
| `book_copies` | Physical copies with barcode, shelf location and status |
| `loans` | One row per issue, with issue, due and return dates |
| `fines` | Late fees linked to a loan |

**Key design choice:** a unique index on a generated column in `loans` guarantees a copy can never have two open loans at the same time, even if two staff members issue it simultaneously.

## Stored Procedures

| Procedure | What it does |
|-----------|--------------|
| `issue_book(copy_id, user_id, days, OUT loan_id)` | Checks the copy is available, the user is active and under their limit, and fines are under $10, then creates the loan |
| `return_book(copy_id, new_status, daily_fine, OUT fine)` | Closes the loan, frees the copy (or marks it damaged or lost) and creates a fine if late |
| `renew_book(loan_id, days, OUT new_due)` | Extends the due date, up to 2 renewals and not once overdue |

## Views

- `v_active_loans`: everything currently checked out
- `v_overdue_loans`: overdue items with days late and the fine so far
- `v_book_availability`: total and available copies for each title

## Getting Started

**Requirements:** MySQL 8.0.16 or later (earlier versions ignore `CHECK` constraints).

**Using MySQL Workbench**
1. Connect to your MySQL server.
2. Choose **File > Open SQL Script** and select `library_db_mysql.sql`.
3. Run the whole script with the lightning-bolt icon.
4. Refresh the Schemas panel and open `library_db`.

**Using the command line**
```bash
mysql -u root -p < library_db_mysql.sql
```

> The script begins with `DROP DATABASE IF EXISTS library_db`, so it recreates that database from scratch.

## Usage Examples

```sql
USE library_db;

-- Issue copy 2 to user 1 for 14 days
CALL issue_book(2, 1, 14, @loan_id);
SELECT @loan_id;

-- Renew the loan by 14 days
CALL renew_book(@loan_id, 14, @new_due);

-- Return the copy (mark available, $0.50/day late fee)
CALL return_book(2, 'available', 0.50, @fine);
SELECT @fine;
```

## Tracking Queries

```sql
-- Who has which book?
SELECT * FROM v_active_loans ORDER BY due_at;

-- Overdue books and who to contact
SELECT full_name, email, title, days_overdue, fine_so_far
FROM v_overdue_loans ORDER BY days_overdue DESC;

-- Is a title available right now?
SELECT title, available_copies, total_copies
FROM v_book_availability WHERE title LIKE '%database%';

-- Outstanding fines per user
SELECT u.full_name, SUM(f.amount) AS unpaid_total
FROM fines f
JOIN loans l ON l.loan_id = f.loan_id
JOIN users u ON u.user_id = l.user_id
WHERE f.paid_at IS NULL
GROUP BY u.user_id, u.full_name;
```

More queries (user history, copy history, books due soon, most borrowed titles) are at the end of `library_db_mysql.sql`.

## Project Structure

```
.
├── library_db_mysql.sql   # schema, procedures, views, sample data, queries
└── README.md
```

## Possible Improvements

- Reservations / hold queue for books that are on loan
- Separate staff accounts and audit logging
- A web or desktop front end that calls the stored procedures
