// Linux only (Package.swift adds this target only on a Linux host). The
// system libsqlite3 from `libsqlite3-dev`; nothing of SQLite is vendored.
#include <sqlite3.h>
