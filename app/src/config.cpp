#include "config.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSaveFile>
#include <QStandardPaths>

Config Config::load(const QString &file) {
    Config config;
    config.configFile = file.isEmpty() ? QDir::homePath() + "/.config/banter/config.json" : file;
    config.dataDirectory = QDir::homePath() + "/.local/share/banter";
    config.cacheDirectory = QDir::homePath() + "/.cache/banter";

    QFile input(config.configFile);
    if (input.open(QIODevice::ReadOnly)) {
        const QJsonObject object = QJsonDocument::fromJson(input.readAll()).object();
        if (object.value("host").isString() && !object.value("host").toString().trimmed().isEmpty())
            config.host = object.value("host").toString().trimmed();
        if (object.value("remote_command").isArray()) {
            QStringList command;
            for (const auto &part : object.value("remote_command").toArray())
                command << part.toString();
            if (!command.isEmpty())
                config.remoteCommand = command;
        }
        if (object.value("cache_mb").isDouble() && object.value("cache_mb").toDouble() > 0)
            config.cacheCapBytes = qint64(object.value("cache_mb").toDouble() * 1024 * 1024);
    }

    // A developer override, as a JSON argv array: BANTER_COMMAND='["./fake-banterd"]'.
    const QByteArray override = qgetenv("BANTER_COMMAND");
    if (!override.isEmpty())
        for (const auto &part : QJsonDocument::fromJson(override).array())
            config.command << part.toString();
    if (!qEnvironmentVariableIsEmpty("BANTER_DATA_DIR"))
        config.dataDirectory = qEnvironmentVariable("BANTER_DATA_DIR");
    if (!qEnvironmentVariableIsEmpty("BANTER_CACHE_DIR"))
        config.cacheDirectory = qEnvironmentVariable("BANTER_CACHE_DIR");
    return config;
}

bool Config::save() const {
    QDir().mkpath(QFileInfo(configFile).absolutePath());
    QJsonObject object;
    QFile input(configFile);
    if (input.open(QIODevice::ReadOnly))
        object = QJsonDocument::fromJson(input.readAll()).object();
    input.close();
    object["host"] = host;
    QSaveFile output(configFile);
    if (!output.open(QIODevice::WriteOnly))
        return false;
    output.write(QJsonDocument(object).toJson());
    return output.commit();
}

// An argv array, never a shell string: the host and command go to ssh as
// separate arguments. ConnectTimeout keeps an unreachable Mac from hanging
// for the kernel's two-minute TCP timeout before the banner can say so.
QStringList Config::argv() const {
    if (!command.isEmpty())
        return command;
    return QStringList{"ssh", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ConnectTimeout=10",
                       host} + remoteCommand;
}

QString Config::describe() const {
    return command.isEmpty() ? host : QFileInfo(command.value(command.size() > 1 ? 1 : 0)).fileName();
}
