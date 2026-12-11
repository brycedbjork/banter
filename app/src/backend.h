#pragma once

#include <QDateTime>
#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QSet>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

#include "config.h"
#include "connection.h"
#include "notifier.h"

class Cache;
class PortalPicker;
class RowsModel;
class Store;
struct OutboxItem;

// The app's state and work, handed to QML as `backend`: one connection to
// banterd, the local mirror, the attachment cache, the queue of writes the Mac
// hasn't confirmed yet, and the chat list and open thread built from them.
class Backend : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString connectionState READ connectionState NOTIFY connectionChanged)
    Q_PROPERTY(QString host READ host NOTIFY connectionChanged)
    Q_PROPERTY(QString lastError READ lastError NOTIFY connectionChanged)
    Q_PROPERTY(int retryIn READ retryIn NOTIFY retryInChanged)
    Q_PROPERTY(QString lastSynced READ lastSynced NOTIFY connectionChanged)
    Q_PROPERTY(QVariantMap capabilities READ capabilities NOTIFY capabilitiesChanged)
    Q_PROPERTY(bool locked READ locked NOTIFY capabilitiesChanged)
    Q_PROPERTY(bool needsAccessibility READ needsAccessibility NOTIFY capabilitiesChanged)
    Q_PROPERTY(QObject *chats READ chats CONSTANT)
    Q_PROPERTY(QObject *thread READ thread CONSTANT)
    Q_PROPERTY(QString currentChat READ currentChat NOTIFY currentChatChanged)
    Q_PROPERTY(QVariantMap currentChatInfo READ currentChatInfo NOTIFY currentChatInfoChanged)
    Q_PROPERTY(QString typingName READ typingName NOTIFY typingChanged)
    Q_PROPERTY(int queuedCount READ queuedCount NOTIFY outboxChanged)
    Q_PROPERTY(int heldCount READ heldCount NOTIFY outboxChanged)
    Q_PROPERTY(int unreadTotal READ unreadTotal NOTIFY chatsUpdated)
    Q_PROPERTY(bool setupDone READ setupDone NOTIFY setupChanged)
    Q_PROPERTY(bool askToConnect READ askToConnect NOTIFY setupChanged)
    Q_PROPERTY(QVariantList checks READ checks NOTIFY setupChanged)
    Q_PROPERTY(bool hasMore READ hasMore NOTIFY threadChanged)
    Q_PROPERTY(int savedMessages READ savedMessages NOTIFY chatsUpdated)
    Q_PROPERTY(QVariantList peopleResults READ peopleResults NOTIFY searchChanged)
    Q_PROPERTY(QVariantList messageResults READ messageResults NOTIFY searchChanged)
    Q_PROPERTY(bool windowActive READ windowActive WRITE setWindowActive NOTIFY windowActiveChanged)
    Q_PROPERTY(QString notice READ notice NOTIFY noticeChanged)
    Q_PROPERTY(int tick READ tick NOTIFY tickChanged)
    // ctrl n: a new message whose recipients are still being picked.
    Q_PROPERTY(bool composing READ composing NOTIFY composeChanged)
    Q_PROPERTY(QVariantList recipients READ recipients NOTIFY composeChanged)
    Q_PROPERTY(QVariantList suggestions READ suggestions NOTIFY suggestionsChanged)

public:
    explicit Backend(const Config &config, QObject *parent = nullptr);
    ~Backend() override;

    void start();
    Store *store() const { return m_store; }
    Cache *cache() const { return m_cache; }
    Connection *connection() const { return m_connection; }
    Notifier *notifier() const { return m_notifier; }

    QString connectionState() const;
    QString host() const { return m_config.host; }
    QString lastError() const;
    int retryIn() const { return m_connection->retryIn(); }
    QString lastSynced() const;
    QVariantMap capabilities() const { return m_capabilities; }
    bool locked() const;
    bool needsAccessibility() const;
    QObject *chats() const;
    QObject *thread() const;
    RowsModel *chatModel() const { return m_chatModel; }
    RowsModel *threadModel() const { return m_threadModel; }
    QString currentChat() const { return m_currentChat; }
    QVariantMap currentChatInfo() const { return m_currentChatInfo; }
    QString typingName() const;
    int queuedCount() const;
    int heldCount() const;
    int unreadTotal() const;
    bool setupDone() const;
    // On a first run banter connects only once the person says so: nothing
    // reaches the Mac before the first-run window's Connect.
    bool askToConnect() const;
    QVariantList checks() const;
    bool hasMore() const;
    int savedMessages() const;
    QVariantList peopleResults() const { return m_peopleResults; }
    QVariantList messageResults() const { return m_messageResults; }
    bool windowActive() const { return m_windowActive; }
    void setWindowActive(bool active);
    QString notice() const { return m_notice; }
    int tick() const { return m_tick; }
    bool composing() const { return m_composing; }
    QVariantList recipients() const;
    QVariantList suggestions() const { return m_suggestions; }

    // The clock banter reads, fixed by BANTER_NOW for the screenshot harness.
    static QDateTime now();
    void markSynced();

    Q_INVOKABLE void openChat(const QString &guid);
    Q_INVOKABLE void closeChat();
    Q_INVOKABLE QString nextChat(int step) const;
    Q_INVOKABLE QString nextUnread() const;
    Q_INVOKABLE void togglePin(const QString &guid);
    Q_INVOKABLE void loadOlder();

    // A new message: pick people (from chats banter knows and the Mac's
    // Contacts, or a raw number or email), see the chat Messages would use
    // for them, and send. The first send starts the chat if there is none.
    Q_INVOKABLE void startCompose();
    Q_INVOKABLE void cancelCompose();
    Q_INVOKABLE void searchRecipients(const QString &query);
    // Empty when added, or why not.
    Q_INVOKABLE QString addRecipient(const QString &handle, const QString &name = {});
    Q_INVOKABLE void removeRecipient(int index = -1);
    Q_INVOKABLE QString sendCompose(const QString &text);
    // A phone number or email as chat.db stores it, or empty: banterd's rules.
    static QString normalizeHandle(const QString &raw);
    // What two spellings of a handle share: an email, a number's last 10 digits.
    static QString handleKey(const QString &handle);
    // The chat banter knows with exactly these people, or empty.
    QString knownChatWith(const QStringList &handles) const;

    // Writes. Each returns an empty string when it went out or was queued, or
    // the reason it can't happen, for the window to say.
    Q_INVOKABLE QString sendText(const QString &text);
    Q_INVOKABLE QString sendReply(const QString &guid, int part, const QString &text);
    Q_INVOKABLE QString react(const QString &guid, int part, const QString &kind, const QString &emoji = {});
    Q_INVOKABLE QString edit(const QString &guid, int part, const QString &text);
    Q_INVOKABLE QString unsend(const QString &guid, int part);
    Q_INVOKABLE QString markRead(const QString &chat);
    Q_INVOKABLE QString sendFile(const QString &path);
    Q_INVOKABLE QString pasteImage();
    Q_INVOKABLE bool clipboardHasImage() const;
    Q_INVOKABLE QString attachFile();
    Q_INVOKABLE void setTyping(bool on);
    Q_INVOKABLE void cancelOutbox(const QString &clientId);
    Q_INVOKABLE void retryOutbox(const QString &clientId);
    Q_INVOKABLE void retryNow();

    // What a write method can do right now: ok, locked, not_built, ..., or
    // offline when banter isn't connected.
    Q_INVOKABLE QString capability(const QString &method) const;
    // Why a capability state stops an action, in a sentence.
    Q_INVOKABLE QString explainCapability(const QString &method) const;
    // not_built or no_grant: the action is explained, never queued or held.
    bool refuses(const QString &method) const;
    static QString capabilityKey(const QString &method, const QString &target);
    // The actions open on one message: tapback, reply, edit and unsend with
    // what's left of Messages' time windows, and its receipts.
    Q_INVOKABLE QVariantMap messageActions(const QString &guid) const;
    Q_INVOKABLE QString lastEditable() const;
    Q_INVOKABLE void openAttachment(const QString &guid);
    // Has Messages on the Mac download a photo or file it doesn't have yet.
    // Not queued behind sends: it answers here, and the attachment's caption
    // says Downloading… until the photo lands or Messages says it can't.
    Q_INVOKABLE QString downloadAttachment(const QString &guid);
    // The first attachment of a message the Mac doesn't have, or empty.
    Q_INVOKABLE QString missingAttachment(const QString &messageGuid) const;
    // Fetches a photo at full size for the lightbox; attachmentViewable says where.
    Q_INVOKABLE void viewAttachment(const QString &guid);
    Q_INVOKABLE void copyText(const QString &text);

    Q_INVOKABLE void search(const QString &query, bool onlyCurrentChat);
    Q_INVOKABLE int jumpTo(const QString &chat, const QString &guid);

    Q_INVOKABLE void finishSetup();
    Q_INVOKABLE void checkAgain();
    Q_INVOKABLE void dismissNotice();

    // For the quick-reply window: the chat a reply goes to, and its last
    // incoming message.
    Q_INVOKABLE QVariantMap quickReplyTarget(const QString &chat) const;
    Q_INVOKABLE QString sendTextTo(const QString &chat, const QString &text);

    QVariantMap chatRow(const QJsonObject &chat) const;
    QList<QVariantMap> threadRows() const;
    static QString formatListTime(const QString &iso);
    static QString formatDayDivider(const QDateTime &time);
    static QString formatSize(qint64 bytes);
    static QString fileMark(const QString &name, const QString &mime);
    static QString fileDetail(const QString &name, const QString &mime, qint64 bytes);
    QString photoFor(const QString &contactId, const QString &chat, const QString &hash) const;

signals:
    void attachmentViewable(const QString &guid, const QString &url);
    void connectionChanged();
    void retryInChanged();
    void capabilitiesChanged();
    void currentChatChanged();
    void currentChatInfoChanged();
    void typingChanged();
    void outboxChanged();
    void chatsUpdated();
    void setupChanged();
    void threadChanged();
    void searchChanged();
    void windowActiveChanged();
    void noticeChanged();
    void tickChanged();
    void composeChanged();
    void suggestionsChanged();
    // The window asks to be shown on a chat (a notification was clicked).
    void showChat(const QString &chat);
    void quickReplyRequested(const QString &chat);
    // Live now and fully caught up: subscribed and the chat list refreshed.
    void synced();
    void messageArrived(const QString &chat, const QString &guid);

private:
    void onOpened(const QJsonObject &hello);
    void onNotification(const QString &method, const QJsonObject &params);
    void applyCursor(const QJsonObject &params);
    void subscribe();
    void refreshChats(bool full = false);
    void loadPage(const QString &chat, qint64 beforeRowid);
    void setCapabilities(const QJsonObject &capabilities);
    void setLive(bool live);
    void rebuildChats();
    void rebuildThread();
    void autoDownload();
    void retryMarkRead(const QString &chat);
    void rebuildCurrentInfo();
    void scheduleRebuild();
    void setCurrentChat(const QString &guid);
    void updateComposeTarget();
    void buildSuggestions();
    QString newChatKey() const;
    QString describeCreateError(const OutboxItem &item, const RpcError &error) const;

    QString enqueue(const QString &method, const QString &chat, const QJsonObject &params, const QString &reason = {});
    void pump();
    void finishWrite(const QString &clientId, const QJsonValue &result, const RpcError &error);
    void sendFileChunks(const QString &clientId, const QString &path, qint64 size, qint64 from);

    void fetchPhoto(const QString &contactId, const QString &chat, const QString &hash) const;
    void fetchAttachment(const QString &guid, const QString &variant, std::function<void(const QString &path)> done = {}) const;
    void fetchChunk(const QString &guid, const QString &variant, qint64 offset) const;

    void notifyIncoming(const QJsonObject &message);
    void notifyReaction(const QJsonObject &message, const QJsonObject &reaction);
    void onNotificationAction(const QString &chat, const QString &guid, const QString &key);
    void setNotice(const QString &notice);
    QString nameOf(const QJsonObject &person) const;
    QString previewOf(const QJsonObject &message, const QJsonObject &chat, bool withSender) const;
    QString reactionPreview(const QJsonObject &reaction, const QJsonObject &target, const QJsonObject &chat, bool withSender) const;

    Config m_config;
    Store *m_store;
    Cache *m_cache;
    Connection *m_connection;
    Notifier *m_notifier;
    PortalPicker *m_picker = nullptr;
    RowsModel *m_chatModel;
    RowsModel *m_threadModel;

    bool m_live = false;
    bool m_subscribing = false;
    bool m_everOpened = false;
    QString m_setupError; // no_db_access and other first-run failures
    int m_chatsKnown = -1;
    bool m_chatsMore = false;
    QVariantMap m_capabilities;
    QString m_currentChat;
    QVariantMap m_currentChatInfo;
    int m_threadLimit = 200;
    QHash<QString, bool> m_moreBefore; // chat -> server has older messages
    QHash<QString, QDateTime> m_typing; // chat -> expiry
    QHash<QString, QString> m_typingNames;
    QString m_inFlight; // client_id being written
    QSet<QString> m_matched; // client_ids whose message already arrived
    QVariantList m_peopleResults, m_messageResults;
    QString m_searchQuery;
    int m_searchGeneration = 0;
    bool m_windowActive = false;
    QString m_notice;
    int m_tick = 0;
    // Outgoing typing: what the composer wants, what banterd was last told and
    // for which chat, when, and the last keystroke. typing.set goes out at
    // most every 2 s, and stops after 15 s without a keystroke.
    bool m_typingSent = false;
    bool m_typingWanted = false;
    QString m_typingChat;
    QDateTime m_typingSentAt;
    QDateTime m_typingKeyAt;
    QTimer m_typingFlush;
    void flushTyping();
    void stopTypingNow();

    bool m_composing = false;
    QString m_beforeCompose; // the chat open when ctrl n was pressed
    QList<QVariantMap> m_recipients; // handle, name, contactId, photoHash
    QVariantList m_suggestions;
    QString m_recipientQuery;
    QList<QVariantMap> m_contactMatches; // from banterd's contacts.search
    int m_recipientGeneration = 0;
    int m_findGeneration = 0;

    mutable QSet<QString> m_photoRequests;
    mutable QHash<QString, QString> m_photoAliases; // expected hash -> hash banterd sent
    struct Download {
        QString variant;
        QString mime;
        QString sha256;
        QList<std::function<void(const QString &)>> waiters;
    };
    mutable QHash<QString, Download> m_downloads; // guid|variant -> download
    // attachment guid -> "downloading", or why Messages on the Mac couldn't.
    QHash<QString, QString> m_macDownloads;
    QHash<QString, int> m_autoDownloaded; // per chat, since it was last opened
    QHash<QString, int> m_markReadFailures; // per chat, in a row, since it was last opened
    QHash<QString, QDateTime> m_heldAt; // when banterd last answered "unavailable" for a write
    static constexpr int MarkReadTries = 4;
    static constexpr int MarkReadRetryMs = 4000;
    static constexpr int AutoDownloadPerChat = 12;
    static constexpr int HeldRetryMs = 5000;

    QTimer m_rebuild;
    QTimer m_ticker;
};
