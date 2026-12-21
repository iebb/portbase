Portbase Desktop is an unsigned **x64 preview**. It includes a SQL editor, table browser, charts, column masking and CSV/JSON export. Try the built-in sample database or connect to SQLite, PostgreSQL, MySQL or MariaDB.

- **Windows** — Extract the entire ZIP and open `Portbase.exe`.
- **Linux** — Extract the tar.gz archive and run `./Portbase` inside the extracted directory. A graphical desktop with Electron dependencies and Chromium sandbox support is required.

Connections default to read-only. Credentials are held in memory for the current connection. Saved SQL is stored locally without encryption, so use bound parameters for sensitive values.

This Electron preview does not include SSH, SFTP, Apple sync, AI assistance, row editing or manual transactions. The attached `SHA256SUMS` file covers both archives.
