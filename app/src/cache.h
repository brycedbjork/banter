#pragma once

#include <QByteArray>
#include <QObject>
#include <QString>

// Attachments and contact photos under ~/.cache/banter, kept below a size
// cap by evicting what was used longest ago. Every file is written beside its
// final name and renamed into place only once it checks out, so a half-done
// download or a corrupt chunk never shows.
class Cache : public QObject {
    Q_OBJECT

public:
    explicit Cache(const QString &directory, qint64 capBytes, QObject *parent = nullptr);

    QString directory() const { return m_directory; }
    qint64 cap() const { return m_cap; }
    void setCap(qint64 bytes);

    // The cached file, or empty. Using one marks it recent.
    QString attachment(const QString &guid, const QString &variant);
    QString photo(const QString &hash);

    // Where a download in progress collects its chunks.
    QString partialPath(const QString &guid, const QString &variant) const;
    // Moves a finished download into the cache if its sha256 (hex) matches;
    // removes it and returns empty if not.
    QString commitAttachment(const QString &guid, const QString &variant, const QString &mime, const QString &sha256);
    QString storePhoto(const QString &hash, const QString &mime, const QByteArray &data);

    qint64 totalSize() const;
    void enforceCap();

    static QString extensionFor(const QString &mime);
    static QString sha256Of(const QString &path);

private:
    QString key(const QString &guid, const QString &variant) const;
    QString find(const QString &subdirectory, const QString &stem);
    QString m_directory;
    qint64 m_cap;
};
