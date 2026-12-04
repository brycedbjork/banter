#include "cache.h"

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QRegularExpression>
#include <QSaveFile>
#include <algorithm>

Cache::Cache(const QString &directory, qint64 capBytes, QObject *parent)
    : QObject(parent), m_directory(directory), m_cap(capBytes) {
    QDir().mkpath(m_directory + "/attachments");
    QDir().mkpath(m_directory + "/photos");
    QDir().mkpath(m_directory + "/partial");
}

void Cache::setCap(qint64 bytes) {
    m_cap = bytes;
    enforceCap();
}

QString Cache::extensionFor(const QString &mime) {
    static const QHash<QString, QString> known{
        {"image/jpeg", "jpg"}, {"image/png", "png"}, {"image/gif", "gif"}, {"image/heic", "heic"},
        {"image/webp", "webp"}, {"image/svg+xml", "svg"}, {"video/quicktime", "mov"}, {"video/mp4", "mp4"},
        {"audio/x-caf", "caf"}, {"audio/mp4", "m4a"}, {"audio/mpeg", "mp3"}, {"application/pdf", "pdf"},
        {"text/plain", "txt"}, {"text/vcard", "vcf"}};
    return known.value(mime, "bin");
}

QString Cache::sha256Of(const QString &path) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(&file);
    return QString::fromLatin1(hash.result().toHex());
}

// Guids come from the Mac and may hold any character; hash them into a safe
// file name.
QString Cache::key(const QString &guid, const QString &variant) const {
    static const QRegularExpression safe("^[a-z]+$");
    const QString v = safe.match(variant).hasMatch() ? variant : "original";
    return QString::fromLatin1(QCryptographicHash::hash(guid.toUtf8(), QCryptographicHash::Sha1).toHex()) + "-" + v;
}

QString Cache::find(const QString &subdirectory, const QString &stem) {
    const QDir dir(m_directory + "/" + subdirectory);
    const QStringList matches = dir.entryList({stem + ".*"}, QDir::Files);
    if (matches.isEmpty())
        return {};
    const QString path = dir.filePath(matches.first());
    // Marks it as recently used, for eviction.
    QFile file(path);
    if (file.open(QIODevice::ReadWrite))
        file.setFileTime(QDateTime::currentDateTime(), QFileDevice::FileModificationTime);
    return path;
}

QString Cache::attachment(const QString &guid, const QString &variant) {
    return find("attachments", key(guid, variant));
}

QString Cache::photo(const QString &hash) {
    static const QRegularExpression safe("^[A-Za-z0-9._-]{1,128}$");
    if (!safe.match(hash).hasMatch())
        return {};
    return find("photos", hash);
}

QString Cache::partialPath(const QString &guid, const QString &variant) const {
    return m_directory + "/partial/" + key(guid, variant) + ".part";
}

QString Cache::commitAttachment(const QString &guid, const QString &variant, const QString &mime,
                                const QString &sha256) {
    const QString partial = partialPath(guid, variant);
    if (sha256Of(partial).compare(sha256, Qt::CaseInsensitive) != 0) {
        QFile::remove(partial);
        return {};
    }
    const QString target = m_directory + "/attachments/" + key(guid, variant) + "." + extensionFor(mime);
    QFile::remove(target);
    if (!QFile::rename(partial, target)) {
        QFile::remove(partial);
        return {};
    }
    enforceCap();
    return QFileInfo::exists(target) ? target : QString();
}

QString Cache::storePhoto(const QString &hash, const QString &mime, const QByteArray &data) {
    static const QRegularExpression safe("^[A-Za-z0-9._-]{1,128}$");
    if (!safe.match(hash).hasMatch() || data.isEmpty())
        return {};
    // A photo's hash is a SHA-256 of its bytes when banterd can compute one;
    // when it's that shape, hold the bytes to it.
    static const QRegularExpression sha("^[0-9a-f]{64}$");
    if (sha.match(hash).hasMatch()
        && QString::fromLatin1(QCryptographicHash::hash(data, QCryptographicHash::Sha256).toHex()) != hash)
        return {};
    const QString target = m_directory + "/photos/" + hash + "." + extensionFor(mime);
    QSaveFile file(target);
    if (!file.open(QIODevice::WriteOnly))
        return {};
    file.write(data);
    if (!file.commit())
        return {};
    enforceCap();
    return QFileInfo::exists(target) ? target : QString();
}

qint64 Cache::totalSize() const {
    qint64 total = 0;
    for (const QString &sub : {QStringLiteral("attachments"), QStringLiteral("photos")}) {
        QDirIterator it(m_directory + "/" + sub, QDir::Files);
        while (it.hasNext()) {
            it.next();
            total += it.fileInfo().size();
        }
    }
    return total;
}

void Cache::enforceCap() {
    QList<QFileInfo> files;
    qint64 total = 0;
    for (const QString &sub : {QStringLiteral("attachments"), QStringLiteral("photos")}) {
        QDirIterator it(m_directory + "/" + sub, QDir::Files);
        while (it.hasNext()) {
            it.next();
            files << it.fileInfo();
            total += it.fileInfo().size();
        }
    }
    if (total <= m_cap)
        return;
    std::sort(files.begin(), files.end(),
              [](const QFileInfo &a, const QFileInfo &b) { return a.lastModified() < b.lastModified(); });
    for (const QFileInfo &file : files) {
        if (total <= m_cap)
            break;
        if (QFile::remove(file.absoluteFilePath()))
            total -= file.size();
    }
}
