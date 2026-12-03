# Library Management Database (MySQL)

Relational database for managing books, users and loan transactions.

## Tables
users, authors, categories, books, book_authors, book_copies, loans, fines

## Features
- Issue, return and renew books via stored procedures
- Automatic late fines ($0.50/day)
- Views for active loans, overdue loans and book availability

## Setup
Requires MySQL 8.0.16+.
1. Open MySQL Workbench and connect to your server.
2. File > Open SQL Script > `library_db_mysql.sql`
3. Run the whole script.

## Example
CALL issue_book(2, 1, 14, @loan_id);
CALL return_book(2, 'available', 0.50, @fine);