# Portbase for Windows and Linux

This Electron preview runs on x64 PCs. It opens a temporary SQLite sample with a query ready to edit. Extract the entire archive before starting Portbase.exe on Windows or ./Portbase on Linux. The builds are unsigned. Linux needs a graphical desktop with the libraries required by Electron and support for Chromium sandboxing.

## Using the workspace

- Choose **New Connection** to open or create a SQLite file, or connect directly to PostgreSQL, MySQL or MariaDB. Clear **Read-only** when opening a connection if you need to write. Each write asks for confirmation.
- Choose a table to browse up to 200 rows. Press **Ctrl+Enter** to run one statement or the selected SQL. Use :name for bound values. The parameter dialog distinguishes NULL from empty text.
- Use **Explain** for a read-only query plan. The monitor lists running queries, connections, locks and replication on supported servers. Access depends on your database permissions.
- Results stop at 10,000 rows or 32 MiB. Filter, sort, and mask columns before copying or exporting. Export covers all loaded rows matching the filter. Bar charts show up to 100 numeric values.
- CSV uses unquoted \N for SQL NULL and quoted "" for empty text. Binary values use hex. Text starting with spreadsheet formula characters is prefixed with an apostrophe. JSON stores column names separately from positional rows and preserves numeric literals. Use a precision-aware parser for large numbers.

## Connections and storage

Each query opens a new connection. The default timeout is 30 seconds. Cancelling closes the client connection. Check server state before retrying an interrupted write. Use a limited database account even in read-only mode.

System-CA TLS is the default. Review a new CA with your provider before accepting it. Imported and accepted CAs and database credentials last only for the current connection. Prefer TLS permits unencrypted connections if the server explicitly reports no TLS support. Plaintext Only sends credentials and data without TLS.

Saved query text is stored locally without encryption. Use parameters for sensitive values. Query history stays in memory. There is no Apple Keychain or iCloud sync, SSH or SFTP, AI assistant, row editor, or manual transaction session in this preview.

## Build

From Desktop with Node.js 26 and npm installed, run the following commands. Packaging uses tar and, on macOS and Linux, zip. The build reads the artwork and ten translation catalogs from the parent repository.

~~~sh
npm ci
npm test
npm run smoke
npm run package
~~~

The archives and SHA256SUMS appear under ../build/desktop. To build one target, use npm run package -- win32 or npm run package -- linux.

Desktop changes on master build and test the packaged client on both Windows and Linux. After both pass, the workflow publishes a GitHub prerelease named desktop-vX.Y.Z for a new package version. Existing releases remain unchanged. To prepare the next preview, update RELEASE.md and run npm version patch --no-git-tag-version from Desktop before committing. Manual runs only publish when the publish option is selected on master.

The optional integration tests use PG_TEST_PORT, MYSQL_TEST_PORT and MARIA_TEST_PORT. Set these only for disposable loopback test servers. The tests create and drop a temporary test table. Use a local PostgreSQL role named portbase or the local MySQL/MariaDB root account in an isolated test instance.
