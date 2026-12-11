#pragma once

#include <QDateTime>
#include <QJsonObject>
#include <QSet>
#include <QList>
#include <QObject>
#include <QSqlDatabase>

// A write the app owes banterd: a send while offline, or a tapback held while
// the Mac is locked. Kept in SQLite so quitting doesn't lose it, and replayed
// with the same client_id so banterd never performs it twice.
struct OutboxItem {
    QString clientId;
    qint64 seq = 0;
    QString chat;
    QString method;
    QJsonObject params;
    QString state; // queued, held, sending, failed
    QString error;
    QDateTime created;
};

// The local mirror under ~/.local/share/banter: chats and the messages banter
// has seen, as banterd sent them, so the window opens instantly, reads while
// offline and searches without the Mac. banterd's chat.db stays the truth;
// this is a cache keyed by its guids.
class Store : public QObject {
    Q_OBJECT

public:
    explicit Store(const QString &path, QObject *parent = nullptr);
    ~Store() override;

    bool isOpen() const { return m_open; }
    QString path() const { return m_path; }

    QString meta(const QString &key) const;
    void setMeta(const QString &key, const QString &value);

    // A different Mac or a rebuilt chat.db: forget its chats and messages.
    void reset();

    void upsertChat(const QJsonObject &chat);
    QList<QJsonObject> chats() const;
    QJsonObject chat(const QString &guid) const;
    void setLocalPinned(const QString &guid, bool pinned);
    bool localPinned(const QString &guid) const;

    // Returns true when the message is new to the mirror.
    bool upsertMessage(const QJsonObject &message);
    // Drops the chat's mirrored Mac rows with rowid in [low, high] that aren't in keep.
    // Drops this chat's mirrored messages sent in [low, high] that aren't in keep.
    int dropMissing(const QString &chat, const QString &low, const QString &high, const QSet<QString> &keep);
    QJsonObject message(const QString &guid) const;
    // The newest `limit` messages before `beforeRowid` (all when < 0), oldest first.
    QList<QJsonObject> messages(const QString &chat, int limit, qint64 beforeRowid = -1) const;
    int messageCount(const QString &chat = {}) const;
    QList<QJsonObject> search(const QString &query, const QString &chat = {}, int limit = 50) const;

    void addOutbox(const OutboxItem &item);
    void updateOutbox(const QString &clientId, const QString &state, const QString &error = {});
    void setOutboxParams(const QString &clientId, const QJsonObject &params);
    void removeOutbox(const QString &clientId);
    QList<OutboxItem> outbox(const QString &chat = {}) const;
    OutboxItem outboxItem(const QString &clientId) const;

    // Lowercase with accents removed, the way search compares text.
    static QString normalize(const QString &text);
    static QJsonObject withoutPluginPayloads(QJsonObject message);
    static QString messageText(const QJsonObject &message);

signals:
    void chatsChanged();
    void messagesChanged(const QString &chat);
    void outboxChanged();

private:
    bool exec(const QString &sql);
    QString m_path;
    QString m_name;
    bool m_open = false;
};
