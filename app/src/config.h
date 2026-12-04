#pragma once

#include <QString>
#include <QStringList>

// Where banter connects and keeps its copies. Read from
// ~/.config/banter/config.json, which the user writes by hand when the Mac
// isn't called "workstation":
//   { "host": "my-mac", "remote_command": ["/opt/homebrew/bin/banterd", "serve"],
//     "cache_mb": 1024 }
struct Config {
    QString host = "workstation";
    QStringList remoteCommand{"banterd", "serve"};
    // A whole argv in place of ssh, for tests and the screenshot harness.
    QStringList command;
    QString dataDirectory;  // ~/.local/share/banter: the SQLite mirror
    QString cacheDirectory; // ~/.cache/banter: attachments and photos
    qint64 cacheCapBytes = 1024LL * 1024 * 1024;
    QString configFile;

    static Config load(const QString &file = {});
    bool save() const;
    QStringList argv() const;
    QString describe() const;
};
