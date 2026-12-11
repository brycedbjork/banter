#include "backend.h"

#include <QClipboard>
#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QImage>
#include <QJsonArray>
#include <QJsonDocument>
#include <QLocale>
#include <QMimeData>
#include <QRegularExpression>
#include <QUrl>
#include <QUuid>
#include <algorithm>

#include "cache.h"
#include "portalpicker.h"
#include "rowsmodel.h"
#include "store.h"

namespace {

QDateTime parseTime(const QString &iso) {
    if (iso.isEmpty())
        return {};
    QDateTime time = QDateTime::fromString(iso, Qt::ISODateWithMs);
    if (!time.isValid())
        time = QDateTime::fromString(iso, Qt::ISODate);
    return time.toLocalTime();
}

QString shortTime(const QDateTime &time) {
    // Qt's English short format puts a narrow no-break space before AM/PM;
    // JetBrains Mono draws it fine, but a plain space matches the rest.
    return QLocale().toString(time.time(), QLocale::ShortFormat).replace(QChar(0x202F), ' ');
}

QString firstName(const QString &name) {
    static const QRegularExpression letters("\\p{L}");
    if (!letters.match(name).hasMatch())
        return name;
    return name.section(' ', 0, 0);
}

QString durationText(double seconds) {
    const int s = int(seconds + .5);
    return QString("%1:%2").arg(s / 60).arg(s % 60, 2, 10, QChar('0'));
}

constexpr qint64 TypingGapMs = 2000;
constexpr qint64 TypingIdleMs = 15000;

const QStringList WriteMethods{"send.text", "send.file", "chat.create", "react", "reply", "edit", "unsend", "chat.markRead"};

int deadlineSeconds(const QString &method) {
    if (method == "send.file")
        return 60;
    if (method == "send.text" || method == "reply")
        return 15;
    if (method == "chat.create")
        return 20;
    if (method == "attachment.download")
        return 60;
    return 10;
}

// WhatsApp's reactions are emoji: banter's six tapback keys send the nearest of
// WhatsApp's (banterd maps them the same way, see its WhatsAppReactions).
const QList<QPair<QString, QString>> &whatsAppReactions() {
    static const QList<QPair<QString, QString>> list{{"love", "❤️"}, {"like", "👍"},      {"dislike", "👎"},
                                                     {"laugh", "😂"}, {"emphasize", "😮"}, {"question", "🙏"}};
    return list;
}

// Emoji compared without variation selectors: ❤ and ❤️ are the same reaction.
QString bareEmoji(QString s) {
    s.remove(QChar(0xFE0F));
    s.remove(QChar(0xFE0E));
    return s;
}

QString reactionGlyph(const QString &kind, const QString &emoji) {
    static const QHash<QString, QString> glyphs{{"love", "♥"},      {"like", "👍"},     {"dislike", "👎"},
                                                {"laugh", "😂"},     {"emphasize", "‼"}, {"question", "?"},
                                                {"sticker", "▣"}};
    if (kind == "emoji" && !emoji.isEmpty())
        return emoji;
    return glyphs.value(kind, "•");
}

} // namespace

Backend::Backend(const Config &config, QObject *parent)
    : QObject(parent), m_config(config) {
    m_store = new Store(config.dataDirectory + "/banter.db", this);
    m_cache = new Cache(config.cacheDirectory, config.cacheCapBytes, this);
    m_connection = new Connection(config.argv(), this);
    m_notifier = new Notifier(this);
    // Mark-as-read is retried by itself, never shown as unsent: failed ones an
    // earlier version kept are dropped.
    for (const OutboxItem &item : m_store->outbox())
        if (item.method == "chat.markRead" && item.state == "failed")
            m_store->removeOutbox(item.clientId);
    m_chatModel = new RowsModel({"key", "guid", "name", "preview", "sms", "time", "unread", "photo1", "photo2",
                                 "glyph", "typing", "pinned", "isGroup", "service"},
                                this);
    m_threadModel = new RowsModel({"key", "type", "guid", "part", "fromMe", "text", "sender", "time", "sms", "link",
                                   "attachments", "reactions", "held", "edited", "editedWas", "replyQuote",
                                   "threadReplies", "receipt", "clientId", "sendState", "error", "rowid", "gapBefore"},
                                  this);

    m_rebuild.setSingleShot(true);
    m_rebuild.setInterval(10);
    connect(&m_rebuild, &QTimer::timeout, this, [this] {
        rebuildChats();
        rebuildThread();
        rebuildCurrentInfo();
    });
    connect(m_store, &Store::chatsChanged, this, &Backend::scheduleRebuild);
    connect(m_store, &Store::messagesChanged, this, [this](const QString &chat) {
        if (chat.isEmpty() || chat == m_currentChat)
            scheduleRebuild();
    });
    connect(m_store, &Store::outboxChanged, this, [this] {
        scheduleRebuild();
        emit outboxChanged();
    });

    connect(m_connection, &Connection::opened, this, &Backend::onOpened);
    connect(m_connection, &Connection::notification, this, &Backend::onNotification);
    connect(m_connection, &Connection::stateChanged, this, [this] {
        if (!m_connection->isOpen())
            setLive(false);
        emit connectionChanged();
        emit retryInChanged();
        emit setupChanged();
    });
    connect(m_connection, &Connection::lastErrorChanged, this, &Backend::connectionChanged);
    connect(m_notifier, &Notifier::actionInvoked, this, &Backend::onNotificationAction);

    // A one-second pulse: the retry countdown, typing expiry, and the edit and
    // unsend windows counting down in the actions menu.
    m_ticker.setInterval(1000);
    connect(&m_ticker, &QTimer::timeout, this, [this] {
        ++m_tick;
        emit tickChanged();
        if (m_connection->state() == Connection::Waiting)
            emit retryInChanged();
        bool expired = false;
        const QDateTime current = QDateTime::currentDateTimeUtc();
        for (auto it = m_typing.begin(); it != m_typing.end();) {
            if (it.value() < current) {
                it = m_typing.erase(it);
                expired = true;
            } else {
                ++it;
            }
        }
        if (expired) {
            for (auto it = m_typingNames.begin(); it != m_typingNames.end();)
                it = m_typing.contains(it.key()) ? std::next(it) : m_typingNames.erase(it);
            emit typingChanged();
            scheduleRebuild();
        }
        // A pause in typing stops the indicator, as Messages' own composer does.
        if (m_typingSent && m_typingWanted && m_typingKeyAt.isValid() && m_typingKeyAt.msecsTo(current) > TypingIdleMs) {
            m_typingWanted = false;
            flushTyping();
        }
    });
    m_ticker.start();
    m_typingFlush.setSingleShot(true);
    connect(&m_typingFlush, &QTimer::timeout, this, &Backend::flushTyping);

    const QJsonObject saved = QJsonDocument::fromJson(m_store->meta("capabilities").toUtf8()).object();
    m_capabilities = saved.toVariantMap();
    rebuildChats();
}

Backend::~Backend() {
    m_connection->stop();
}

void Backend::start() {
    m_connection->start();
}

QObject *Backend::chats() const { return m_chatModel; }
QObject *Backend::thread() const { return m_threadModel; }

QDateTime Backend::now() {
    static const QDateTime fixed = qEnvironmentVariableIsEmpty("BANTER_NOW")
        ? QDateTime()
        : QDateTime::fromString(qEnvironmentVariable("BANTER_NOW"), Qt::ISODate);
    return fixed.isValid() ? fixed : QDateTime::currentDateTimeUtc();
}

// Connection ----------------------------------------------------------------

QString Backend::connectionState() const {
    if (m_live)
        return "live";
    switch (m_connection->state()) {
    case Connection::Connecting:
    case Connection::Open:
        return "connecting";
    default:
        return "offline";
    }
}

QString Backend::lastError() const {
    return m_connection->lastError();
}

QString Backend::lastSynced() const {
    // While live, banter is in sync right now; "· live" says so.
    if (m_live)
        return QString();
    const QDateTime time = parseTime(m_store->meta("synced")).toLocalTime();
    if (!time.isValid())
        return QString();
    const QDate today = now().toLocalTime().date();
    if (time.date() == today)
        return shortTime(time);
    if (time.date() == today.addDays(-1))
        return tr("yesterday %1").arg(shortTime(time));
    return tr("%1, %2").arg(QLocale().toString(time.date(), "MMM d"), shortTime(time));
}

void Backend::markSynced() {
    m_store->setMeta("synced", now().toString(Qt::ISODate));
}

bool Backend::locked() const {
    for (auto it = m_capabilities.begin(); it != m_capabilities.end(); ++it)
        if (it.value().toString() == "locked")
            return true;
    return false;
}

void Backend::retryNow() {
    m_connection->retryNow();
}

void Backend::setLive(bool live) {
    if (live == m_live)
        return;
    m_live = live;
    if (!live) {
        m_inFlight.clear();
        markSynced(); // the last moment banter was in step with the Mac
    }
    emit connectionChanged();
    emit capabilitiesChanged();
    emit setupChanged();
}

void Backend::onOpened(const QJsonObject &hello) {
    m_everOpened = true;
    m_setupError.clear();
    const QString dbId = hello.value("db_id").toString();
    const QString known = m_store->meta("db_id");
    if (!known.isEmpty() && known != dbId) {
        // A different Mac, or a rebuilt chat.db: the guids and cursor here no
        // longer mean anything.
        m_store->reset();
        m_matched.clear();
        m_moreBefore.clear();
    }
    m_store->setMeta("db_id", dbId);
    m_store->setMeta("server", hello.value("server").toString());
    m_store->setMeta("macos", hello.value("macos").toString());
    setCapabilities(hello.value("capabilities").toObject());
    subscribe();
    emit setupChanged();
}

void Backend::subscribe() {
    m_subscribing = true;
    const QString cursor = m_store->meta("cursor");
    const QString before = cursor;
    m_connection->request("subscribe", {{"cursor", cursor.isEmpty() ? QJsonValue() : QJsonValue(cursor)}},
                          [this, before](const QJsonValue &result, const RpcError &error) {
                              if (error.kind == "disconnected")
                                  return;
                              if (error.kind == "cursor_expired") {
                                  // Too far behind to replay: start from now and
                                  // take the chat list and open thread fresh.
                                  m_store->setMeta("cursor", {});
                                  subscribe();
                                  return;
                              }
                              m_subscribing = false;
                              if (error.isNull()) {
                                  const QString cursor = result.toObject().value("cursor").toString();
                                  // Replayed events carried their own cursors; only
                                  // take the answer's when it moves us on.
                                  if (!cursor.isEmpty() && m_store->meta("cursor") == before)
                                      m_store->setMeta("cursor", cursor);
                              } else {
                                  setNotice(tr("Couldn't subscribe to changes: %1").arg(error.message));
                              }
                              refreshChats();
                          });
}

void Backend::refreshChats(bool) {
    m_connection->request("chats.list", {{"limit", 100}, {"before", QJsonValue()}},
                          [this](const QJsonValue &result, const RpcError &error) {
                              if (error.kind == "disconnected")
                                  return;
                              if (!error.isNull()) {
                                  m_setupError = error.kind;
                                  emit setupChanged();
                                  setLive(true);
                                  return;
                              }
                              const QJsonObject object = result.toObject();
                              const QJsonArray chats = object.value("chats").toArray();
                              for (const auto &chat : chats)
                                  m_store->upsertChat(chat.toObject());
                              m_chatsKnown = int(chats.size());
                              m_chatsMore = object.value("more").toBool();
                              markSynced();
                              setLive(true);
                              if (!m_currentChat.isEmpty())
                                  loadPage(m_currentChat, -1);
                              emit setupChanged();
                              emit synced();
                              pump();
                          });
}

void Backend::loadPage(const QString &chat, qint64 beforeRowid) {
    m_connection->request("messages.page",
                          {{"chat", chat},
                           {"before_rowid", beforeRowid < 0 ? QJsonValue() : QJsonValue(beforeRowid)},
                           {"limit", 50}},
                          [this, chat, beforeRowid](const QJsonValue &result, const RpcError &error) {
                              if (!error.isNull())
                                  return;
                              const QJsonObject object = result.toObject();
                              // The page is the Mac's word on its range: rows mirrored there
                              // that it no longer sends (a tapback mirrored by an older
                              // banterd, say) go.
                              // Pages go by time, so the range is the page's first and last
                              // sent times (only up to its newest: a live message may land past
                              // it while the page is on its way).
                              QSet<QString> keep;
                              QString low, high;
                              for (const auto &value : object.value("messages").toArray()) {
                                  const QJsonObject message = value.toObject();
                                  m_store->upsertMessage(message);
                                  keep.insert(message.value("guid").toString());
                                  const QString sent = message.value("sent").toString();
                                  if (!sent.isEmpty()) {
                                      low = low.isEmpty() ? sent : qMin(low, sent);
                                      high = qMax(high, sent);
                                  }
                              }
                              Q_UNUSED(beforeRowid)
                              if (!object.value("more").toBool())
                                  low = QString(); // nothing older on the Mac
                              m_store->dropMissing(chat, low, high, keep);
                              m_moreBefore[chat] = object.value("more").toBool();
                              emit threadChanged();
                          });
}

void Backend::applyCursor(const QJsonObject &params) {
    const QString cursor = params.value("cursor").toString();
    if (!cursor.isEmpty()) {
        m_store->setMeta("cursor", cursor);
        markSynced();
    }
}

void Backend::onNotification(const QString &method, const QJsonObject &params) {
    if (method == "message.added" || method == "message.changed") {
        const QJsonObject message = params.value("message").toObject();
        const QString chatGuid = message.value("chat").toString(params.value("chat").toString());
        const QJsonObject before = method == "message.changed" ? m_store->message(message.value("guid").toString()) : QJsonObject();
        const bool isNew = m_store->upsertMessage(message);
        const bool fromMe = message.value("from_me").toBool();
        QJsonObject chat = m_store->chat(chatGuid);
        const QJsonObject last = chat.value("last_message").toObject();
        const bool newest = message.value("sent").toString() >= last.value("sent").toString()
            || last.value("guid").toString() == message.value("guid").toString();
        if (!chat.isEmpty() && newest && message.value("kind").toString("message") != "group_event") {
            chat["last_message"] = message;
            if (method == "message.added" && isNew && !fromMe && !(chatGuid == m_currentChat && m_windowActive))
                chat["unread"] = chat.value("unread").toInt() + 1;
            m_store->upsertChat(chat);
        }
        if (method == "message.added") {
            if (!fromMe && m_typing.remove(chatGuid)) {
                m_typingNames.remove(chatGuid);
                emit typingChanged();
            }
            if (fromMe) {
                // The Mac's row for a send still in flight: hide the pending
                // copy now rather than showing the message twice until the
                // write's answer lands.
                const QString text = Store::messageText(message);
                for (const OutboxItem &item : m_store->outbox(chatGuid))
                    if (item.state == "sending" && item.params.value("text").toString() == text)
                        m_matched.insert(item.clientId);
            }
            if (isNew && !fromMe) {
                if (!m_subscribing)
                    notifyIncoming(message);
                emit messageArrived(chatGuid, message.value("guid").toString());
                if (chatGuid == m_currentChat && m_windowActive && capability(capabilityKey("chat.markRead", chatGuid)) == "ok")
                    markRead(chatGuid);
            }
        }
        // Someone reacting to one of mine: a notification, as Messages and WhatsApp send.
        if (method == "message.changed" && message.value("from_me").toBool() && !m_subscribing) {
            const auto key = [](const QJsonObject &r) {
                return QStringList{r.value("sender").toObject().value("handle").toString(), r.value("kind").toString(),
                                   r.value("emoji").toString(), r.value("at").toString()}.join('|');
            };
            QSet<QString> had;
            for (const auto &value : before.value("reactions").toArray())
                had.insert(key(value.toObject()));
            const QDateTime recent = QDateTime::currentDateTimeUtc().addSecs(-600);
            for (const auto &value : message.value("reactions").toArray()) {
                const QJsonObject r = value.toObject();
                if (r.value("from_me").toBool() || had.contains(key(r)))
                    continue;
                const QDateTime at = QDateTime::fromString(r.value("at").toString(), Qt::ISODateWithMs);
                if (at.isValid() && at < recent)
                    continue;
                notifyReaction(message, r);
            }
        }
        applyCursor(params);
    } else if (method == "chat.changed") {
        m_store->upsertChat(params.value("chat").toObject());
        applyCursor(params);
    } else if (method == "contacts.changed") {
        refreshChats();
    } else if (method == "typing") {
        const QString chat = params.value("chat").toString();
        const QString who = params.value("who").toString();
        if (params.value("active").toBool()) {
            m_typing[chat] = QDateTime::currentDateTimeUtc().addSecs(60);
            if (who.isEmpty())
                m_typingNames.remove(chat);
            else
                m_typingNames[chat] = who;
        } else {
            m_typing.remove(chat);
            m_typingNames.remove(chat);
        }
        emit typingChanged();
        scheduleRebuild();
    } else if (method == "capabilities.changed") {
        setCapabilities(params.value("capabilities").toObject());
    }
}

void Backend::setCapabilities(const QJsonObject &capabilities) {
    m_capabilities = capabilities.toVariantMap();
    m_store->setMeta("capabilities", QString::fromUtf8(QJsonDocument(capabilities).toJson(QJsonDocument::Compact)));
    emit capabilitiesChanged();
    emit setupChanged();
    pump();
}

// Writes to a WhatsApp chat, message or attachment have capabilities of their
// own: whatsapp.<method>. Everything else is Messages'.
QString Backend::capabilityKey(const QString &method, const QString &target) {
    return target.startsWith(QLatin1String("whatsapp:")) ? QStringLiteral("whatsapp.") + method : method;
}

QString Backend::capability(const QString &method) const {
    if (!m_live)
        return "offline";
    const QString state = m_capabilities.value(method).toString();
    return state.isEmpty() ? "not_built" : state;
}

bool Backend::refuses(const QString &method) const {
    // Neither comes back by itself: a missing grant waits on someone at the
    // Mac, so holding the action here would only pretend it will go.
    const QString state = capability(method);
    return state == "not_built" || state == "no_grant";
}

bool Backend::needsAccessibility() const {
    return capability("react") == "no_grant";
}

QString Backend::explainCapability(const QString &key) const {
    const QString state = capability(key);
    if (state == "ok")
        return {};
    const bool whatsApp = key.startsWith(QLatin1String("whatsapp."));
    const QString method = whatsApp ? key.mid(9) : key;
    if (whatsApp && state == "whatsapp_down")
        return tr("WhatsApp isn't open on %1. It goes out once it is.").arg(m_config.host);
    if (whatsApp && state == "no_grant")
        return tr("Needs Accessibility for banterd on %1: System Settings › Privacy & Security › Accessibility.").arg(m_config.host);
    if (whatsApp && state == "not_built")
        return tr("banter can't do this on WhatsApp yet.");
    if (state == "offline")
        return tr("Not connected to %1. It goes out when banter reconnects.").arg(m_config.host);
    if (state == "locked")
        return tr("%1's screen is locked. Held here until it's unlocked.").arg(m_config.host);
    if (state == "no_grant")
        return method.startsWith("send.")
            ? tr("banterd isn't allowed to control Messages on %1 yet.").arg(m_config.host)
            : tr("Needs Accessibility for banterd on %1: System Settings › Privacy & Security › Accessibility.").arg(m_config.host);
    if (state == "messages_down")
        return tr("Messages isn't running on %1.").arg(m_config.host);
    if (state == "agent_down")
        return tr("banterd agent isn't running on %1.").arg(m_config.host);
    if (state == "not_built")
        return tr("banterd can't do this yet.");
    return tr("%1 hasn't said whether it can do this yet.").arg(m_config.host);
}

// Chats and the thread -----------------------------------------------------

void Backend::scheduleRebuild() {
    if (!m_rebuild.isActive())
        m_rebuild.start();
}

QString Backend::nameOf(const QJsonObject &person) const {
    const QString name = person.value("name").toString();
    return name.isEmpty() ? person.value("handle").toString() : name;
}

QString Backend::previewOf(const QJsonObject &message, const QJsonObject &chat, bool withSender) const {
    if (message.isEmpty())
        return {};
    if (message.value("kind").toString() == "group_event")
        return message.value("group_event").toObject().value("text").toString();
    if (message.value("kind").toString() == "unsent_notice")
        return message.value("from_me").toBool() ? tr("You unsent a message") : tr("Unsent a message");
    QStringList texts;
    for (const auto &value : message.value("parts").toArray()) {
        const QJsonObject part = value.toObject();
        if (part.value("kind").toString() == "text") {
            texts << part.value("text").toString().simplified();
            continue;
        }
        const QJsonObject a = part.value("attachment").toObject();
        const QString mime = a.value("mime").toString();
        if (a.value("is_voice").toBool())
            texts << tr("Voice message · %1").arg(durationText(a.value("duration").toDouble()));
        else if (a.value("is_sticker").toBool())
            texts << tr("Sticker");
        else if (mime.startsWith("image/"))
            texts << tr("Photo");
        else if (mime.startsWith("video/"))
            texts << tr("Video");
        else
            texts << a.value("name").toString();
    }
    const QString text = texts.join(' ');
    if (message.value("from_me").toBool())
        return tr("You: %1").arg(text);
    if (withSender && chat.value("is_group").toBool())
        return QString("%1: %2").arg(firstName(nameOf(message.value("sender").toObject())), text);
    return text;
}

// "Loved “dinner at 8?”", "Ada reacted 🎉 to a photo", "You liked “…”": what Messages
// shows for a reaction in the list and in its notification.
QString Backend::reactionPreview(const QJsonObject &reaction, const QJsonObject &target, const QJsonObject &chat,
                                 bool withSender) const {
    QString what;
    const QString text = target.value("text").toString().simplified();
    const QString mime = target.value("mime").toString();
    if (!text.isEmpty())
        what = QString("“%1”").arg(text.length() > 60 ? text.left(59) + "…" : text);
    else if (mime.startsWith("image/"))
        what = tr("a photo");
    else if (mime.startsWith("video/"))
        what = tr("a video");
    else if (!mime.isEmpty())
        what = tr("an attachment");
    else
        what = tr("a message");
    const QString kind = reaction.value("kind").toString();
    QString line;
    if (kind == "love") line = tr("Loved %1").arg(what);
    else if (kind == "like") line = tr("Liked %1").arg(what);
    else if (kind == "dislike") line = tr("Disliked %1").arg(what);
    else if (kind == "laugh") line = tr("Laughed at %1").arg(what);
    else if (kind == "emphasize") line = tr("Emphasized %1").arg(what);
    else if (kind == "question") line = tr("Questioned %1").arg(what);
    else if (kind == "sticker") line = tr("Reacted with a sticker to %1").arg(what);
    else line = tr("Reacted %1 to %2").arg(reaction.value("emoji").toString(), what);
    if (reaction.value("from_me").toBool())
        return tr("You: %1").arg(line);
    if (withSender && chat.value("is_group").toBool())
        return QString("%1: %2").arg(firstName(nameOf(reaction.value("sender").toObject())), line);
    return line;
}

QString Backend::photoFor(const QString &contactId, const QString &chat, const QString &hash) const {
    if (hash.isEmpty())
        return {};
    const QString path = m_cache->photo(m_photoAliases.value(hash, hash));
    if (!path.isEmpty())
        return QUrl::fromLocalFile(path).toString();
    fetchPhoto(contactId, chat, hash);
    return {};
}

QVariantMap Backend::chatRow(const QJsonObject &chat) const {
    const QString guid = chat.value("chat").toString();
    const QString name = chat.value("name").toString();
    const bool isGroup = chat.value("is_group").toBool();
    const QJsonObject last = chat.value("last_message").toObject();
    const bool typing = m_typing.contains(guid);
    // A reaction newer than the last message is what the list shows, as Messages does.
    const QJsonObject reaction = chat.value("last_reaction").toObject();
    const bool reactedLast = !reaction.isEmpty() && reaction.value("at").toString() > last.value("sent").toString();
    QVariantMap row{{"key", guid},
                    {"guid", guid},
                    {"name", name},
                    {"isGroup", isGroup},
                    {"service", chat.value("service").toString()},
                    {"sms", !typing && chat.value("service").toString() == "SMS"},
                    {"unread", chat.value("unread").toInt()},
                    {"typing", typing},
                    {"preview", typing ? (isGroup && m_typingNames.contains(guid) ? tr("%1 is typing…").arg(firstName(m_typingNames.value(guid)))
                                                                                     : tr("typing…"))
                                       : reactedLast ? reactionPreview(reaction, reaction.value("message").toObject(), chat, true)
                                                     : previewOf(last, chat, true)},
                    {"time", formatListTime(reactedLast ? reaction.value("at").toString() : last.value("sent").toString())},
                    {"pinned", chat.value("pinned").toBool() || chat.value("local_pinned").toBool()}};

    // Square photos: the contact's, the group's, or two members' for a group
    // without one. Short codes, unknown numbers and people without a photo
    // get a plain tile.
    const QJsonObject photo = chat.value("photo").toObject();
    const QJsonArray participants = chat.value("participants").toArray();
    QString photo1, photo2;
    if (photo.value("kind").toString() == "group")
        photo1 = photoFor({}, guid, photo.value("hash").toString());
    else if (photo.value("kind").toString() == "contact" && !participants.isEmpty())
        photo1 = photoFor(participants.first().toObject().value("contact_id").toString(), {},
                          photo.value("hash").toString());
    if (photo1.isEmpty() && isGroup) {
        QStringList found;
        for (const auto &value : participants) {
            const QJsonObject p = value.toObject();
            const QString url = photoFor(p.value("contact_id").toString(), {}, p.value("photo_hash").toString());
            if (!url.isEmpty())
                found << url;
            if (found.size() == 2)
                break;
        }
        if (found.size() == 2) {
            photo1 = found.at(0);
            photo2 = found.at(1);
        } else if (found.size() == 1) {
            photo1 = found.at(0);
        }
    }
    row["photo1"] = photo1;
    row["photo2"] = photo2;
    static const QRegularExpression shortCode("^\\d{3,6}$"), phone("^[+\\d][\\d\\s().-]{6,}$");
    QString glyph;
    if (shortCode.match(name).hasMatch())
        glyph = "#";
    else if (phone.match(name).hasMatch() || name.contains('@'))
        glyph = "?";
    else {
        const QStringList words = name.split(' ', Qt::SkipEmptyParts);
        for (const QString &word : words.mid(0, 2))
            glyph += word.at(0).toUpper();
    }
    row["glyph"] = glyph;
    return row;
}

void Backend::rebuildChats() {
    QList<QJsonObject> chats = m_store->chats();
    std::stable_sort(chats.begin(), chats.end(), [](const QJsonObject &a, const QJsonObject &b) {
        const bool pa = a.value("pinned").toBool() || a.value("local_pinned").toBool();
        const bool pb = b.value("pinned").toBool() || b.value("local_pinned").toBool();
        return pa && !pb;
    });
    QList<QVariantMap> rows;
    for (const QJsonObject &chat : chats)
        rows << chatRow(chat);
    m_chatModel->setRows(rows);
    emit chatsUpdated();
}

void Backend::rebuildCurrentInfo() {
    QVariantMap info;
    if (m_currentChat.startsWith("new:")) {
        QStringList names;
        QJsonArray participants;
        for (const QVariantMap &r : m_recipients) {
            names << (r.value("name").toString().isEmpty() ? r.value("handle").toString()
                                                          : (m_recipients.size() > 1 ? firstName(r.value("name").toString())
                                                                                     : r.value("name").toString()));
            participants << QJsonObject{{"handle", r.value("handle").toString()}, {"contact_id", r.value("contactId").toString()},
                                        {"name", r.value("name").toString()}, {"photo_hash", r.value("photoHash").toString()}};
        }
        const bool group = m_recipients.size() > 1;
        QJsonObject chat{{"chat", m_currentChat}, {"name", names.join(", ")}, {"is_group", group}, {"participants", participants},
                         {"service", "iMessage"}, {"photo", QJsonObject{{"kind", group ? "none" : "contact"},
                                                                        {"hash", m_recipients.isEmpty() ? QString() : m_recipients.first().value("photoHash").toString()}}}};
        info = chatRow(chat);
        info["subtitle"] = group ? tr("New group · %n people", "", int(m_recipients.size()) + 1) : tr("New message");
        info["isNew"] = true;
        info["unreadElsewhere"] = unreadTotal();
    } else if (!m_currentChat.isEmpty()) {
        const QJsonObject chat = m_store->chat(m_currentChat);
        info = chatRow(chat);
        const QJsonArray participants = chat.value("participants").toArray();
        const QString service = chat.value("service").toString("iMessage");
        info["subtitle"] = chat.value("is_group").toBool()
            ? tr("%1 · %n people", "", int(participants.size()) + 1).arg(service)
            : QString("%1 · %2").arg(service, participants.isEmpty()
                                                  ? QString()
                                                  : participants.first().toObject().value("handle").toString());
        info["unreadElsewhere"] = unreadTotal() - chat.value("unread").toInt();
    }
    if (info != m_currentChatInfo) {
        m_currentChatInfo = info;
        emit currentChatInfoChanged();
    }
}

QString Backend::formatListTime(const QString &iso) {
    const QDateTime time = parseTime(iso);
    if (!time.isValid())
        return {};
    const QDate today = now().toLocalTime().date();
    const int days = time.date().daysTo(today);
    if (days <= 0)
        return shortTime(time);
    if (days < 7)
        return QLocale().dayName(time.date().dayOfWeek(), QLocale::ShortFormat);
    if (time.date().year() == today.year())
        return QLocale().toString(time.date(), "MMM d");
    return QLocale().toString(time.date(), QLocale::ShortFormat);
}

QString Backend::formatDayDivider(const QDateTime &time) {
    const QDate today = now().toLocalTime().date();
    const int days = time.date().daysTo(today);
    if (days <= 0)
        return tr("Today %1").arg(shortTime(time));
    if (days == 1)
        return tr("Yesterday %1").arg(shortTime(time));
    if (days < 7)
        return QString("%1 %2").arg(QLocale().dayName(time.date().dayOfWeek()), shortTime(time));
    return QString("%1 %2").arg(QLocale().toString(time.date(), time.date().year() == today.year() ? "MMM d" : "MMM d, yyyy"),
                                shortTime(time));
}

QString Backend::formatSize(qint64 bytes) {
    if (bytes < 1024)
        return tr("%1 B").arg(bytes);
    if (bytes < 1024 * 1024)
        return tr("%1 KB").arg(QLocale().toString(bytes / 1024.0, 'f', 0));
    return tr("%1 MB").arg(QLocale().toString(bytes / 1048576.0, 'f', 1));
}

// A file's kind in a few letters, for its card: its extension, else its type's.
QString Backend::fileMark(const QString &name, const QString &mime) {
    if (mime.startsWith("audio/"))
        return QStringLiteral("▶");
    const int dot = name.lastIndexOf('.');
    const QString ext = dot > 0 ? name.mid(dot + 1) : QString();
    if (!ext.isEmpty() && ext.size() <= 4 && !ext.contains(' '))
        return ext.toUpper();
    static const QHash<QString, QString> known{{"application/pdf", "PDF"}, {"text/plain", "TXT"}, {"application/zip", "ZIP"},
                                               {"text/vcard", "VCF"}, {"text/csv", "CSV"}};
    const QString base = mime.section(';', 0, 0).trimmed();
    if (known.contains(base))
        return known.value(base);
    const QString sub = base.section('/', 1);
    return sub.size() >= 2 && sub.size() <= 4 ? sub.toUpper() : QStringLiteral("FILE");
}

// Under a file's name on its card: its kind and size.
QString Backend::fileDetail(const QString &name, const QString &mime, qint64 bytes) {
    const QString mark = fileMark(name, mime);
    const QString kind = mime.startsWith("audio/") ? tr("Audio") : mark == "FILE" ? QString() : mark;
    return kind.isEmpty() ? formatSize(bytes) : kind + " · " + formatSize(bytes);
}

QList<QVariantMap> Backend::threadRows() const {
    QList<QVariantMap> rows;
    if (m_currentChat.isEmpty())
        return rows;
    const QJsonObject chat = m_store->chat(m_currentChat);
    const bool isGroup = chat.value("is_group").toBool();
    const QList<QJsonObject> messages = m_store->messages(m_currentChat, m_threadLimit);
    const QList<OutboxItem> outbox = m_store->outbox(m_currentChat);

    // Tapbacks still owed to the Mac show on their message as held.
    QHash<QString, QStringList> held;
    for (const OutboxItem &item : outbox)
        if (item.method == "react" && !item.params.value("remove").toBool())
            held[item.params.value("guid").toString()]
                << reactionGlyph(item.params.value("kind").toString(), item.params.value("emoji").toString());

    int lastFromMe = -1;
    for (int i = 0; i < messages.size(); ++i)
        if (messages.at(i).value("from_me").toBool() && messages.at(i).value("kind").toString("message") == "message")
            lastFromMe = i;

    QDateTime previous;
    QString previousSender;
    for (int i = 0; i < messages.size(); ++i) {
        const QJsonObject m = messages.at(i);
        const QString guid = m.value("guid").toString();
        const QDateTime sent = parseTime(m.value("sent").toString());
        bool divider = false;
        if (!previous.isValid() || previous.secsTo(sent) > 3600 || previous.date() != sent.date()) {
            rows << QVariantMap{{"key", "day:" + guid}, {"type", "day"}, {"text", formatDayDivider(sent)}};
            divider = true;
            previousSender.clear();
        }
        const bool gap = previous.isValid() && previous.secsTo(sent) > 300;
        previous = sent;
        const QString kind = m.value("kind").toString("message");
        const bool fromMe = m.value("from_me").toBool();
        const QJsonObject sender = m.value("sender").toObject();

        QSet<int> unsent;
        for (const auto &p : m.value("unsent_parts").toArray())
            unsent.insert(p.toInt());
        const QJsonArray parts = m.value("parts").toArray();
        bool anyLeft = false;
        for (const auto &p : parts)
            if (!unsent.contains(p.toObject().value("index").toInt()))
                anyLeft = true;

        if (kind == "group_event") {
            rows << QVariantMap{{"key", "m:" + guid}, {"type", "event"}, {"guid", guid},
                                {"text", m.value("group_event").toObject().value("text").toString()}};
            previousSender.clear();
            continue;
        }
        if (kind == "unsent_notice" || (!parts.isEmpty() && !anyLeft)) {
            rows << QVariantMap{{"key", "m:" + guid}, {"type", "event"}, {"guid", guid},
                                {"text", fromMe ? tr("You unsent a message · %1").arg(shortTime(sent))
                                                : tr("%1 unsent a message · %2").arg(firstName(nameOf(sender)), shortTime(sent))}};
            previousSender.clear();
            continue;
        }

        QStringList texts;
        QVariantList attachments;
        int actionPart = -1;
        for (const auto &value : parts) {
            const QJsonObject part = value.toObject();
            const int index = part.value("index").toInt();
            if (unsent.contains(index))
                continue;
            if (part.value("kind").toString() == "text") {
                texts << part.value("text").toString();
                if (actionPart < 0)
                    actionPart = index;
                continue;
            }
            const QJsonObject a = part.value("attachment").toObject();
            const QString attachmentGuid = a.value("guid").toString();
            const QString mime = a.value("mime").toString();
            const bool available = a.value("available").toBool(true);
            // banterd says when attachment.get thumb answers without the original on the Mac:
            // WhatsApp's own small preview of a photo, a video or a document's first page.
            const bool hasThumb = a.contains("thumb") ? a.value("thumb").toBool() : available;
            const bool standIn = !available && hasThumb;
            const bool image = mime.startsWith("image/") && (available || standIn);
            const bool video = mime.startsWith("video/") && (available || standIn) && !a.value("is_voice").toBool();
            const bool pagePreview = !image && !video && a.value("thumb").toBool();
            QString thumb;
            if (image || video || pagePreview) {
                const QString path = m_cache->attachment(attachmentGuid, "thumb");
                if (!path.isEmpty())
                    thumb = QUrl::fromLocalFile(path).toString();
                else if (m_live)
                    fetchAttachment(attachmentGuid, "thumb");
            }
            const QString macDownload = available ? QString() : m_macDownloads.value(attachmentGuid);
            // Download on the Mac, where banterd can do it at all.
            const bool canDownload = capability(capabilityKey("attachment.download", attachmentGuid)) != "not_built";
            QString label = a.value("name").toString();
            if (a.value("is_voice").toBool())
                label = tr("Voice message · %1").arg(durationText(a.value("duration").toDouble()));
            const double width = a.value("width").toDouble(), height = a.value("height").toDouble();
            attachments << QVariantMap{{"guid", attachmentGuid},
                                       {"name", a.value("name").toString()},
                                       {"label", label},
                                       {"size", formatSize(qint64(a.value("size").toDouble()))},
                                       // Photos and videos show alone, as in Messages; other files
                                       // are a card with their kind and size under the name.
                                       {"caption", macDownload == "downloading" ? tr("Downloading on the Mac…")
                                                   : !macDownload.isEmpty()     ? macDownload
                                                   : !available                 ? tr("Not downloaded on the Mac yet")
                                                                                : QString()},
                                       {"detail", fileDetail(a.value("name").toString(), mime, qint64(a.value("size").toDouble()))},
                                       {"kindMark", fileMark(a.value("name").toString(), mime)},
                                       // Download on the Mac is offered while it isn't there
                                       // and isn't on its way.
                                       {"downloadable", !available && macDownload != "downloading" && canDownload},
                                       {"downloading", macDownload == "downloading"},
                                       {"mime", mime},
                                       {"image", image || video},
                                       {"video", video},
                                       {"thumb", thumb},
                                       // A stand-in is WhatsApp's small square crop: shown at the
                                       // photo's own shape, filled.
                                       {"standIn", standIn && (image || video)},
                                       {"pagePreview", pagePreview},
                                       {"aspect", width > 0 && height > 0 ? height / width : 0.66},
                                       {"available", available}};
            if (actionPart < 0)
                actionPart = index;
        }

        // A link's preview: a card with its image on top, title and site below. A message that
        // is only the link shows just the card.
        QVariantMap link;
        const QJsonObject preview = m.value("link_preview").toObject();
        if (!preview.isEmpty() && !preview.value("url").toString().isEmpty()) {
            auto thumbOf = [this](const QJsonValue &guid) {
                const QString g = guid.toString();
                if (g.isEmpty())
                    return QString();
                const QString path = m_cache->attachment(g, "thumb");
                if (!path.isEmpty())
                    return QUrl::fromLocalFile(path).toString();
                if (m_live)
                    fetchAttachment(g, "thumb");
                return QString();
            };
            const QString url = preview.value("url").toString();
            link = QVariantMap{{"url", url},
                               {"title", preview.value("title").toString()},
                               {"site", preview.value("site").toString()},
                               {"hasImage", !preview.value("image").toString().isEmpty()},
                               {"image", thumbOf(preview.value("image"))},
                               {"icon", thumbOf(preview.value("icon"))}};
            auto bare = [](QString u) {
                u = u.trimmed();
                while (u.endsWith('/'))
                    u.chop(1);
                return u;
            };
            if (bare(texts.join('\n')) == bare(url))
                texts.clear();
        }

        // Tapbacks: one chip per kind, naming the one person or counting them.
        QStringList chips;
        QHash<QString, QStringList> byKind;
        QStringList order;
        for (const auto &value : m.value("reactions").toArray()) {
            const QJsonObject r = value.toObject();
            const QString glyph = reactionGlyph(r.value("kind").toString(), r.value("emoji").toString());
            if (!byKind.contains(glyph))
                order << glyph;
            byKind[glyph] << (r.value("from_me").toBool() ? tr("you") : firstName(nameOf(r.value("sender").toObject())));
        }
        for (const QString &glyph : order) {
            const QStringList who = byKind.value(glyph);
            chips << (who.size() == 1 ? QString("%1 %2").arg(glyph, who.first()) : QString("%1 %2").arg(glyph).arg(who.size()));
        }

        QString editedWas;
        const QJsonArray edits = m.value("edits").toArray();
        if (!edits.isEmpty())
            editedWas = edits.first().toObject().value("text").toString();

        QString replyQuote;
        const QJsonObject replyTo = m.value("reply_to").toObject();
        if (!replyTo.isEmpty()) {
            const QJsonObject original = m_store->message(replyTo.value("guid").toString());
            replyQuote = original.isEmpty() ? tr("a message") : Store::messageText(original).simplified();
        }

        QString receipt;
        if (i == lastFromMe) {
            const QDateTime read = parseTime(m.value("read").toString());
            // WhatsApp keeps whether a message was read, not when.
            if (read.isValid() && m.value("service").toString() == "WhatsApp")
                receipt = tr("Read");
            else if (read.isValid())
                receipt = tr("Read %1").arg(shortTime(read));
            else if (!m.value("delivered").toString().isEmpty())
                receipt = tr("Delivered");
            else if (m.value("service").toString() == "SMS")
                receipt = tr("Sent as text message");
        }

        const QString senderName = fromMe ? QString() : nameOf(sender);
        const bool showSender = isGroup && !fromMe && senderName != previousSender;
        previousSender = fromMe ? QString() : senderName;

        rows << QVariantMap{{"key", "m:" + guid},
                            {"type", "message"},
                            {"guid", guid},
                            {"part", qMax(0, actionPart)},
                            {"fromMe", fromMe},
                            {"text", texts.join('\n')},
                            {"sender", showSender ? firstName(senderName) : QString()},
                            {"time", shortTime(sent)},
                            {"sms", m.value("service").toString() == "SMS"},
                            {"attachments", attachments},
                            {"link", link},
                            {"reactions", chips.join("  ")},
                            {"held", held.value(guid).isEmpty() ? QString()
                                                                : tr("%1 held").arg(held.value(guid).join(' '))},
                            {"edited", !edits.isEmpty()},
                            {"editedWas", editedWas},
                            {"replyQuote", replyQuote},
                            {"threadReplies", m.value("thread_reply_count").toInt()},
                            {"receipt", receipt},
                            {"rowid", m.value("rowid").toVariant()},
                            {"gapBefore", gap && !divider}};
    }

    // Sends the Mac hasn't confirmed: queued offline, held, in flight or failed.
    for (const OutboxItem &item : outbox) {
        if (item.method != "send.text" && item.method != "reply" && item.method != "send.file" && item.method != "chat.create")
            continue;
        if (m_matched.contains(item.clientId))
            continue;
        QString replyQuote;
        if (item.method == "reply") {
            const QJsonObject original = m_store->message(item.params.value("guid").toString());
            replyQuote = Store::messageText(original).simplified();
        }
        rows << QVariantMap{{"key", "out:" + item.clientId},
                            {"type", "pending"},
                            {"clientId", item.clientId},
                            {"fromMe", true},
                            {"text", item.method == "send.file" ? item.params.value("name").toString()
                                                                : item.params.value("text").toString()},
                            {"replyQuote", replyQuote},
                            {"sms", chat.value("service").toString() == "SMS"},
                            {"sendState", item.state},
                            {"error", item.state == "failed" ? item.error
                                      : item.state == "held" ? explainCapability(capabilityKey(item.method, item.chat)) : QString()}};
    }
    return rows;
}

void Backend::rebuildThread() {
    // Every row carries every role, so QML's required properties never see
    // undefined.
    static const QVariantMap defaults{
        {"type", QString()}, {"guid", QString()}, {"part", 0}, {"fromMe", false}, {"text", QString()},
        {"sender", QString()}, {"time", QString()}, {"sms", false}, {"attachments", QVariantList()}, {"link", QVariantMap()},
        {"reactions", QString()}, {"held", QString()}, {"edited", false}, {"editedWas", QString()},
        {"replyQuote", QString()}, {"threadReplies", 0}, {"receipt", QString()}, {"clientId", QString()},
        {"sendState", QString()}, {"error", QString()}, {"rowid", 0}, {"gapBefore", false}};
    QList<QVariantMap> rows = threadRows();
    for (QVariantMap &row : rows)
        for (auto it = defaults.begin(); it != defaults.end(); ++it)
            if (!row.contains(it.key()))
                row.insert(it.key(), it.value());
    m_threadModel->setRows(rows);
    emit threadChanged();
    QTimer::singleShot(0, this, &Backend::autoDownload);
}

// Photos and files the Mac hasn't downloaded, in the chat that's open while
// banter's window is focused: ask Messages for them one at a time, newest
// first, at most AutoDownloadPerChat per chat opening. Each one clicks the photo
// in Messages, which shows that chat there; banter has already marked it read
// on opening, so nobody sees anything new. A failure is never retried
// automatically; its "Download on the Mac" stays for a manual try.
void Backend::autoDownload() {
    if (!m_live || !m_windowActive || m_currentChat.isEmpty() || m_currentChat.startsWith("new:")
        || capability(capabilityKey("attachment.download", m_currentChat)) != "ok")
        return;
    for (auto it = m_macDownloads.cbegin(); it != m_macDownloads.cend(); ++it)
        if (it.value() == "downloading")
            return; // one at a time
    if (m_autoDownloaded.value(m_currentChat) >= AutoDownloadPerChat)
        return;
    const QList<QVariantMap> rows = m_threadModel->rows();
    for (auto row = rows.crbegin(); row != rows.crend(); ++row) {
        for (const QVariant &value : row->value("attachments").toList()) {
            const QVariantMap a = value.toMap();
            const QString guid = a.value("guid").toString();
            if (a.value("available").toBool() || guid.isEmpty() || m_macDownloads.contains(guid))
                continue;
            m_autoDownloaded[m_currentChat] += 1;
            downloadAttachment(guid);
            return;
        }
    }
}

QString Backend::typingName() const {
    if (m_currentChat.isEmpty() || !m_typing.contains(m_currentChat))
        return {};
    const QJsonObject chat = m_store->chat(m_currentChat);
    if (chat.value("is_group").toBool())
        return m_typingNames.contains(m_currentChat) ? firstName(m_typingNames.value(m_currentChat)) : tr("Someone");
    return firstName(chat.value("name").toString());
}

// A mark-as-read isn't something waiting to send: it's left out of these.
int Backend::queuedCount() const {
    int count = 0;
    for (const OutboxItem &item : m_store->outbox())
        if (item.state != "failed" && item.method != "chat.markRead")
            ++count;
    return count;
}

int Backend::heldCount() const {
    int count = 0;
    for (const OutboxItem &item : m_store->outbox())
        if (item.state == "held" && item.method != "chat.markRead")
            ++count;
    return count;
}

int Backend::unreadTotal() const {
    int total = 0;
    for (const QVariantMap &row : m_chatModel->rows())
        total += row.value("unread").toInt();
    return total;
}

int Backend::savedMessages() const {
    return m_store->messageCount();
}

bool Backend::hasMore() const {
    if (m_currentChat.isEmpty())
        return false;
    return m_moreBefore.value(m_currentChat, true) || m_store->messageCount(m_currentChat) > m_threadLimit;
}

void Backend::openChat(const QString &guid) {
    if (m_composing || !m_recipients.isEmpty()) {
        m_composing = false;
        m_recipients.clear();
        m_suggestions.clear();
        emit composeChanged();
        emit suggestionsChanged();
    }
    setCurrentChat(guid);
}

void Backend::setCurrentChat(const QString &guid) {
    if (guid != m_currentChat) {
        stopTypingNow();
        m_currentChat = guid;
        m_threadLimit = 200;
        emit currentChatChanged();
        rebuildThread();
        rebuildCurrentInfo();
        emit typingChanged();
        if (m_live && !guid.isEmpty() && !guid.startsWith("new:"))
            loadPage(guid, -1);
    }
    if (guid.isEmpty() || guid.startsWith("new:"))
        return;
    m_notifier->dismiss(guid);
    m_autoDownloaded.remove(guid);
    m_markReadFailures.remove(guid); // opening a chat earns its mark-as-read fresh tries
    if (m_windowActive && m_store->chat(guid).value("unread").toInt() > 0)
        markRead(guid);
}

void Backend::closeChat() {
    openChat({});
}

QString Backend::nextChat(int step) const {
    const auto &rows = m_chatModel->rows();
    if (rows.isEmpty())
        return {};
    const int current = m_chatModel->indexOf(m_currentChat);
    int next = current < 0 ? (step > 0 ? 0 : int(rows.size()) - 1) : current + step;
    next = qBound(0, next, int(rows.size()) - 1);
    return rows.at(next).value("guid").toString();
}

QString Backend::nextUnread() const {
    const auto &rows = m_chatModel->rows();
    const int current = m_chatModel->indexOf(m_currentChat);
    for (int offset = 1; offset <= rows.size(); ++offset) {
        const QVariantMap &row = rows.at((current + offset + rows.size()) % rows.size());
        if (row.value("unread").toInt() > 0 && row.value("guid").toString() != m_currentChat)
            return row.value("guid").toString();
    }
    return {};
}

void Backend::togglePin(const QString &guid) {
    if (!guid.isEmpty() && !guid.startsWith("new:"))
        m_store->setLocalPinned(guid, !m_store->localPinned(guid));
}

void Backend::loadOlder() {
    if (m_currentChat.isEmpty())
        return;
    const int stored = m_store->messageCount(m_currentChat);
    if (stored > m_threadLimit) {
        m_threadLimit += 100;
        rebuildThread();
        return;
    }
    if (!m_live || !m_moreBefore.value(m_currentChat, true))
        return;
    const QList<QJsonObject> oldest = m_store->messages(m_currentChat, m_threadLimit);
    if (oldest.isEmpty())
        return;
    m_threadLimit += 50;
    loadPage(m_currentChat, oldest.first().value("rowid").toInteger());
}

void Backend::setWindowActive(bool active) {
    if (active == m_windowActive)
        return;
    m_windowActive = active;
    emit windowActiveChanged();
    if (active && !m_currentChat.isEmpty()) {
        m_notifier->dismiss(m_currentChat);
        if (m_store->chat(m_currentChat).value("unread").toInt() > 0)
            markRead(m_currentChat);
        QTimer::singleShot(0, this, &Backend::autoDownload);
    }
}

// Writes -------------------------------------------------------------------

QString Backend::enqueue(const QString &method, const QString &chat, const QJsonObject &params, const QString &) {
    const QString key = capabilityKey(method, chat);
    const QString state = capability(key);
    if (refuses(key))
        return explainCapability(key);
    OutboxItem item;
    item.clientId = QUuid::createUuid().toString(QUuid::WithoutBraces);
    item.chat = chat;
    item.method = method;
    item.params = params;
    item.params["client_id"] = item.clientId;
    item.state = state == "ok" || state == "offline" || state == "unknown" ? "queued" : "held";
    item.error = item.state == "held" ? state : QString();
    item.created = QDateTime::currentDateTimeUtc();
    m_store->addOutbox(item);
    pump();
    return {};
}

void Backend::pump() {
    if (!m_live || !m_inFlight.isEmpty())
        return;
    for (const OutboxItem &item : m_store->outbox()) {
        if (item.state == "failed")
            continue;
        // banterd held this one though the capability says ok (WhatsApp closed
        // a moment ago, say): give it a few seconds before asking again, never
        // a tight loop.
        if (item.state == "held" && m_heldAt.contains(item.clientId)) {
            const qint64 since = m_heldAt.value(item.clientId).msecsTo(QDateTime::currentDateTimeUtc());
            if (since < HeldRetryMs) {
                QTimer::singleShot(HeldRetryMs - since + 50, this, &Backend::pump);
                continue;
            }
            m_heldAt.remove(item.clientId);
        }
        const QString key = capabilityKey(item.method, item.chat);
        const QString state = capability(key);
        if (refuses(key)) {
            if (item.method == "chat.markRead")
                m_store->removeOutbox(item.clientId); // owed again on the next opening
            else
                m_store->updateOutbox(item.clientId, "failed", explainCapability(key));
            continue;
        }
        // `unknown` means banterd will try and confirm against chat.db.
        if (state != "ok" && state != "unknown") {
            if (item.state != "held" || item.error != state)
                m_store->updateOutbox(item.clientId, "held", state);
            continue;
        }
        // One write at a time, oldest first, so messages land in the order
        // they were typed.
        m_inFlight = item.clientId;
        m_store->updateOutbox(item.clientId, "sending");
        const QString clientId = item.clientId;
        if (item.method == "send.file") {
            QJsonObject params = item.params;
            const QString path = params.take("path").toString();
            const qint64 size = qint64(params.value("size").toDouble());
            m_connection->request("send.file", params,
                                  [this, clientId, path, size](const QJsonValue &result, const RpcError &error) {
                                      if (!error.isNull() || result.toObject().value("state").toString() == "confirmed") {
                                          finishWrite(clientId, result, error);
                                          return;
                                      }
                                      // banterd says how much of this upload it
                                      // already holds, so a retry resumes there.
                                      sendFileChunks(clientId, path, size,
                                                     qint64(result.toObject().value("offset").toDouble()));
                                  },
                                  20000);
        } else {
            m_connection->request(item.method, item.params,
                                  [this, clientId](const QJsonValue &result, const RpcError &error) {
                                      finishWrite(clientId, result, error);
                                  },
                                  (deadlineSeconds(item.method) + 15) * 1000);
        }
        return;
    }
}

void Backend::sendFileChunks(const QString &clientId, const QString &path, qint64 size, qint64 from) {
    // 192 KiB of bytes is 256 KiB of base64, the protocol's chunk limit.
    const qint64 chunk = 192 * 1024;
    auto sendFrom = std::make_shared<std::function<void(qint64)>>();
    *sendFrom = [this, clientId, path, size, chunk, sendFrom](qint64 offset) {
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly) || !file.seek(offset)) {
            finishWrite(clientId, {}, {"failed", tr("Can't read %1").arg(QFileInfo(path).fileName()), {}});
            return;
        }
        const QByteArray data = file.read(chunk);
        const qint64 next = offset + data.size();
        m_connection->request("send.file.chunk",
                              {{"client_id", clientId}, {"offset", offset}, {"data", QString::fromLatin1(data.toBase64())}},
                              [this, clientId, next, size, sendFrom](const QJsonValue &result, const RpcError &error) {
                                  if (!error.isNull() || next >= size) {
                                      finishWrite(clientId, result, error);
                                      return;
                                  }
                                  const QJsonValue offset = result.toObject().value("offset");
                                  (*sendFrom)(offset.isDouble() ? qint64(offset.toDouble()) : next);
                              },
                              next >= size ? (deadlineSeconds("send.file") + 15) * 1000 : 30000);
    };
    (*sendFrom)(qBound<qint64>(0, from, size));
}

void Backend::finishWrite(const QString &clientId, const QJsonValue &result, const RpcError &error) {
    if (m_inFlight == clientId)
        m_inFlight.clear();
    const OutboxItem item = m_store->outboxItem(clientId);
    if (item.clientId.isEmpty()) {
        QTimer::singleShot(0, this, &Backend::pump);
        return;
    }
    if (!error.isNull() && item.method == "chat.markRead" && error.kind != "disconnected" && error.kind != "timeout"
        && error.kind != "unavailable") {
        // Never a "Not sent" or a notice: the badge stays, and it's tried again
        // while the chat is open (below, and on the next message or activation).
        m_store->removeOutbox(clientId);
        const int failures = ++m_markReadFailures[item.chat];
        if (failures < MarkReadTries)
            QTimer::singleShot(MarkReadRetryMs, this, [this, chat = item.chat] { retryMarkRead(chat); });
        QTimer::singleShot(0, this, &Backend::pump);
        return;
    }
    if (error.isNull()) {
        const QJsonObject message = result.toObject().value("message").toObject();
        if (!message.isEmpty()) {
            m_store->upsertMessage(message);
            QJsonObject chat = m_store->chat(message.value("chat").toString());
            if (!chat.isEmpty() && message.value("sent").toString() >= chat.value("last_message").toObject().value("sent").toString()
                && item.method != "react" && item.method != "edit" && item.method != "unsend" && item.method != "chat.markRead") {
                chat["last_message"] = message;
                m_store->upsertChat(chat);
            }
        }
        if (item.method == "chat.create") {
            // The chat the first message started (or found): into the list, and
            // open in place of the new message if that is still what's shown.
            QJsonObject chat = result.toObject().value("chat").toObject();
            const QString guid = chat.value("chat").toString();
            if (!guid.isEmpty()) {
                if (chat.value("last_message").toObject().isEmpty() && !message.isEmpty())
                    chat["last_message"] = message;
                m_store->upsertChat(chat);
                if (m_currentChat == item.chat) {
                    m_recipients.clear();
                    setCurrentChat(guid);
                    emit composeChanged();
                }
            }
        }
        if (item.method == "chat.markRead") {
            m_markReadFailures.remove(item.chat);
            const QJsonObject answered = result.toObject().value("chat").toObject();
            QJsonObject chat = answered.isEmpty() ? m_store->chat(item.chat) : answered;
            if (!chat.isEmpty() && chat.value("unread").toInt() != 0) {
                chat["unread"] = 0;
                m_store->upsertChat(chat);
            }
        }
        m_store->removeOutbox(clientId);
        m_matched.remove(clientId);
    } else if (error.kind == "disconnected" || error.kind == "timeout") {
        // Retried with the same client_id, so banterd answers a repeat with
        // the first result instead of sending twice.
        m_store->updateOutbox(clientId, "queued");
    } else if (error.kind == "unavailable") {
        const QString reason = error.data.value("reason").toString("unknown");
        if (reason == "not_built" || reason == "no_grant") {
            // banterd can't do this one at all (a WhatsApp group, say): it won't
            // change by itself, so say why under the message instead of retrying.
            m_matched.remove(clientId);
            m_store->updateOutbox(clientId, "failed", error.message.isEmpty() ? tr("banterd can't do this yet.") : error.message);
        } else {
            m_store->updateOutbox(clientId, "held", reason);
            m_heldAt.insert(clientId, QDateTime::currentDateTimeUtc());
        }
    } else if (error.kind == "unconfirmed") {
        m_matched.remove(clientId);
        m_store->updateOutbox(clientId, "failed",
                              tr("Messages didn't confirm it. Check on %1 before trying again.").arg(m_config.host));
    } else if (error.kind == "refused" && item.method == "chat.create") {
        // Not on iMessage: ↵ on the failed message sends it as a text message,
        // as Messages offers, with the same client_id.
        if (error.data.value("reason").toString() == "not_imessage" && error.data.value("sms_available").toBool()) {
            QJsonObject params = item.params;
            params["allow_sms"] = true;
            m_store->setOutboxParams(clientId, params);
        }
        m_store->updateOutbox(clientId, "failed", describeCreateError(item, error));
    } else if (error.kind == "refused") {
        m_matched.remove(clientId);
        m_store->updateOutbox(clientId, "failed",
                              error.message.isEmpty() ? tr("Messages refused it.") : error.message);
    } else {
        m_matched.remove(clientId);
        m_store->updateOutbox(clientId, "failed", error.message.isEmpty() ? error.kind : error.message);
    }
    // Writes with a row of their own (a send, a reply, a file, a new chat) say
    // what went wrong under it, once; the others (a tapback, an edit, an
    // unsend) as a notice.
    const bool ownRow = item.method == "send.text" || item.method == "reply" || item.method == "send.file"
        || item.method == "chat.create";
    if (!ownRow && item.method != "chat.markRead" && !error.isNull()
        && error.kind != "disconnected" && error.kind != "timeout" && error.kind != "unavailable")
        setNotice(m_store->outboxItem(clientId).error);
    QTimer::singleShot(0, this, &Backend::pump);
}

QString Backend::sendText(const QString &text) {
    return sendTextTo(m_currentChat, text);
}

QString Backend::sendTextTo(const QString &chat, const QString &text) {
    const QString trimmed = text.trimmed();
    if (chat.isEmpty() || trimmed.isEmpty())
        return {};
    if (chat.startsWith("new:")) {
        // The chat doesn't exist until its first message lands on the Mac.
        for (const OutboxItem &item : m_store->outbox(chat))
            if (item.method == "chat.create" && item.state != "failed")
                return tr("Wait for the first message to start this chat.");
        if (m_recipients.isEmpty())
            return tr("Add someone to send to first.");
        QStringList handles;
        for (const QVariantMap &r : m_recipients)
            handles << r.value("handle").toString();
        return enqueue("chat.create", chat, {{"to", QJsonArray::fromStringList(handles)}, {"text", trimmed}});
    }
    return enqueue("send.text", chat, {{"chat", chat}, {"text", trimmed}});
}

QString Backend::sendReply(const QString &guid, int part, const QString &text) {
    const QString trimmed = text.trimmed();
    const QString chat = m_store->message(guid).value("chat").toString(m_currentChat);
    if (trimmed.isEmpty() || chat.isEmpty())
        return {};
    return enqueue("reply", chat, {{"chat", chat}, {"guid", guid}, {"part", part}, {"text", trimmed}});
}

QString Backend::react(const QString &guid, int part, const QString &tapback, const QString &chosen) {
    const QJsonObject message = m_store->message(guid);
    const QString chat = message.value("chat").toString();
    if (chat.isEmpty())
        return tr("That message isn't here any more.");
    QString kind = tapback, emoji = chosen;
    if (guid.startsWith(QLatin1String("whatsapp:")) && kind != "emoji") {
        for (const auto &[k, e] : whatsAppReactions())
            if (k == kind)
                emoji = e;
        kind = "emoji";
    }
    // Choosing the tapback already there takes it back, as in Messages.
    bool remove = false;
    for (const auto &value : message.value("reactions").toArray()) {
        const QJsonObject r = value.toObject();
        if (r.value("from_me").toBool() && r.value("kind").toString() == kind && r.value("part").toInt() == part
            && (kind != "emoji" || bareEmoji(r.value("emoji").toString()) == bareEmoji(emoji)))
            remove = true;
    }
    QJsonObject params{{"chat", chat}, {"guid", guid}, {"part", part}, {"kind", kind}};
    if (!emoji.isEmpty())
        params["emoji"] = emoji;
    if (remove)
        params["remove"] = true;
    return enqueue("react", chat, params);
}

QString Backend::edit(const QString &guid, int part, const QString &text) {
    const QVariantMap actions = messageActions(guid);
    if (!actions.value("canEdit").toBool())
        return actions.value("editWhyNot").toString();
    const QString trimmed = text.trimmed();
    if (trimmed.isEmpty())
        return tr("An edit can't be empty. Unsend it instead.");
    return enqueue("edit", m_store->message(guid).value("chat").toString(), {{"guid", guid}, {"part", part}, {"text", trimmed}});
}

QString Backend::unsend(const QString &guid, int part) {
    const QVariantMap actions = messageActions(guid);
    if (!actions.value("canUnsend").toBool())
        return actions.value("unsendWhyNot").toString();
    return enqueue("unsend", m_store->message(guid).value("chat").toString(), {{"guid", guid}, {"part", part}});
}

void Backend::retryMarkRead(const QString &chat) {
    if (chat == m_currentChat && m_windowActive && m_store->chat(chat).value("unread").toInt() > 0)
        markRead(chat);
}

QString Backend::markRead(const QString &chat) {
    if (chat.isEmpty())
        return {};
    if (refuses(capabilityKey("chat.markRead", chat)))
        return explainCapability(capabilityKey("chat.markRead", chat));
    // Bounded: after MarkReadTries failures in a row it waits for the chat to
    // be opened again.
    if (m_markReadFailures.value(chat) >= MarkReadTries)
        return {};
    // One owed mark-as-read per chat is enough.
    for (const OutboxItem &item : m_store->outbox(chat))
        if (item.method == "chat.markRead" && item.state != "sending")
            return {};
    return enqueue("chat.markRead", chat, {{"chat", chat}});
}

QString Backend::sendFile(const QString &path) {
    const QFileInfo info(path);
    if (m_currentChat.isEmpty())
        return tr("Open a chat first.");
    if (m_currentChat.startsWith("new:"))
        return tr("Send a message first to start this chat, then the photo.");
    if (!info.isFile() || !info.isReadable())
        return tr("Can't read %1").arg(info.fileName());
    return enqueue("send.file", m_currentChat,
                   {{"chat", m_currentChat}, {"name", info.fileName()}, {"size", double(info.size())},
                    {"sha256", Cache::sha256Of(path)}, {"path", info.absoluteFilePath()}});
}

QString Backend::pasteImage() {
    const QImage image = QGuiApplication::clipboard()->image();
    if (image.isNull())
        return tr("There's no image on the clipboard.");
    // Pasted images are kept beside the cache until banterd confirms them.
    const QString directory = m_cache->directory() + "/outgoing";
    QDir().mkpath(directory);
    const QString path = directory + "/" + tr("Pasted image") + " "
        + QDateTime::currentDateTime().toString("yyyy-MM-dd HH.mm.ss") + ".png";
    if (!image.save(path, "PNG"))
        return tr("Couldn't save the pasted image.");
    return sendFile(path);
}

bool Backend::clipboardHasImage() const {
    const QMimeData *data = QGuiApplication::clipboard()->mimeData();
    return data && data->hasImage();
}

QString Backend::attachFile() {
    if (m_currentChat.isEmpty())
        return tr("Open a chat first.");
    if (m_currentChat.startsWith("new:"))
        return tr("Send a message first to start this chat, then the photo.");
    if (!m_picker) {
        m_picker = new PortalPicker(this);
        connect(m_picker, &PortalPicker::picked, this, [this](const QStringList &paths) {
            for (const QString &path : paths) {
                const QString error = sendFile(path);
                if (!error.isEmpty())
                    setNotice(error);
            }
        });
    }
    if (!m_picker->open(tr("Attach a file")))
        return tr("No file picker: xdg-desktop-portal isn't answering.");
    return {};
}

QString Backend::missingAttachment(const QString &messageGuid) const {
    const QJsonObject message = m_store->message(messageGuid);
    const QJsonArray unsent = message.value("unsent_parts").toArray();
    for (const auto &value : message.value("parts").toArray()) {
        const QJsonObject part = value.toObject();
        if (part.value("kind").toString() != "attachment" || unsent.contains(part.value("index")))
            continue;
        const QJsonObject a = part.value("attachment").toObject();
        if (!a.value("available").toBool(true))
            return a.value("guid").toString();
    }
    return {};
}

QString Backend::downloadAttachment(const QString &guid) {
    if (guid.isEmpty() || m_macDownloads.value(guid) == "downloading")
        return {};
    const QString key = capabilityKey("attachment.download", guid);
    const QString state = capability(key);
    if (state == "locked")
        return tr("%1's screen is locked. Unlock it to download this.").arg(m_config.host);
    if (state == "offline")
        return tr("Not connected to %1.").arg(m_config.host);
    if (state != "ok" && state != "unknown")
        return explainCapability(key);
    m_macDownloads[guid] = "downloading";
    rebuildThread();
    const QJsonObject params{{"attachment", guid}, {"client_id", QUuid::createUuid().toString(QUuid::WithoutBraces)}};
    m_connection->request("attachment.download", params,
                          [this, guid](const QJsonValue &result, const RpcError &error) {
                              if (error.isNull()) {
                                  const QJsonObject message = result.toObject().value("message").toObject();
                                  if (!message.isEmpty())
                                      m_store->upsertMessage(message);
                                  m_macDownloads.remove(guid);
                              } else if (error.kind == "unconfirmed" && error.data.value("reason").toString() == "download_failed") {
                                  m_macDownloads[guid] = tr("Messages on %1 couldn't download it").arg(m_config.host);
                              } else if (error.kind == "unconfirmed") {
                                  m_macDownloads[guid] = tr("Messages on %1 didn't finish downloading it").arg(m_config.host);
                              } else if (error.kind == "unavailable") {
                                  m_macDownloads[guid] = capability(capabilityKey("attachment.download", guid)) == "locked"
                                      ? tr("%1's screen is locked").arg(m_config.host)
                                      : explainCapability("attachment.download");
                              } else {
                                  m_macDownloads[guid] = error.message.isEmpty() ? error.kind : error.message;
                              }
                              rebuildThread();
                          },
                          (deadlineSeconds("attachment.download") + 15) * 1000);
    return {};
}

// Called on every change to the composer's text: on while it holds text.
void Backend::setTyping(bool on) {
    if (on)
        m_typingKeyAt = QDateTime::currentDateTimeUtc();
    m_typingWanted = on;
    flushTyping();
}

// Tells banterd what the composer wants, no more often than every 2 s: each
// typing.set drives Messages' window on the Mac.
void Backend::flushTyping() {
    if (m_typingWanted == m_typingSent)
        return;
    if (m_typingWanted && (m_currentChat.isEmpty() || m_currentChat.startsWith("new:")
                           || capability(capabilityKey("typing.set", m_currentChat)) != "ok"))
        return;
    const QDateTime now = QDateTime::currentDateTimeUtc();
    const qint64 since = m_typingSentAt.isValid() ? m_typingSentAt.msecsTo(now) : TypingGapMs;
    if (since < TypingGapMs) {
        if (!m_typingFlush.isActive())
            m_typingFlush.start(int(TypingGapMs - since));
        return;
    }
    if (m_typingWanted)
        m_typingChat = m_currentChat;
    m_typingSent = m_typingWanted;
    m_typingSentAt = now;
    m_connection->request("typing.set", {{"chat", m_typingChat}, {"on", m_typingSent}});
}

// Leaving a chat stops its indicator at once, whatever the throttle says.
void Backend::stopTypingNow() {
    m_typingWanted = false;
    m_typingFlush.stop();
    if (!m_typingSent)
        return;
    m_typingSent = false;
    m_typingSentAt = QDateTime::currentDateTimeUtc();
    m_connection->request("typing.set", {{"chat", m_typingChat}, {"on", false}});
}

void Backend::cancelOutbox(const QString &clientId) {
    // One already on its way can't be called back.
    if (clientId == m_inFlight)
        return;
    m_store->removeOutbox(clientId);
}

void Backend::retryOutbox(const QString &clientId) {
    const OutboxItem item = m_store->outboxItem(clientId);
    if (item.clientId.isEmpty() || item.state != "failed")
        return;
    m_store->updateOutbox(clientId, "queued");
    pump();
}

QVariantMap Backend::messageActions(const QString &guid) const {
    const QJsonObject m = m_store->message(guid);
    QVariantMap result;
    if (m.isEmpty())
        return result;
    const bool fromMe = m.value("from_me").toBool();
    int part = 0;
    QString text;
    for (const auto &value : m.value("parts").toArray()) {
        const QJsonObject p = value.toObject();
        if (p.value("kind").toString() == "text") {
            part = p.value("index").toInt();
            text = p.value("text").toString();
            break;
        }
    }
    const QDateTime sent = QDateTime::fromString(m.value("sent").toString(), Qt::ISODateWithMs);
    const qint64 age = sent.isValid() ? sent.secsTo(now()) : 1e9;
    int edits = 0;
    for (const auto &e : m.value("edits").toArray())
        if (e.toObject().value("part").toInt() == part)
            ++edits;
    const qint64 editLeft = 15 * 60 - age, unsendLeft = 2 * 60 - age;
    const int editsLeft = 5 - edits;

    // A WhatsApp message's writes have capabilities of their own.
    const auto key = [&guid](const QString &method) { return capabilityKey(method, guid); };
    const bool whatsApp = guid.startsWith(QLatin1String("whatsapp:"));
    QString myReaction;
    for (const auto &value : m.value("reactions").toArray())
        if (value.toObject().value("from_me").toBool())
            myReaction = value.toObject().value("kind").toString();
    // On WhatsApp the keys stand for its emoji: your reaction lights the key it came from.
    QStringList glyphs;
    if (whatsApp) {
        QString mine;
        for (const auto &value : m.value("reactions").toArray())
            if (value.toObject().value("from_me").toBool())
                mine = bareEmoji(value.toObject().value("emoji").toString());
        myReaction.clear();
        for (const auto &[k, e] : whatsAppReactions()) {
            glyphs << e;
            if (!mine.isEmpty() && bareEmoji(e) == mine)
                myReaction = k;
        }
    }

    auto note = [this](const QString &method) {  // method: a capability key
        const QString state = capability(method);
        return state == "ok" ? QString()
            : state == "locked" || state == "offline" ? tr("held")
            : state == "no_grant" ? tr("needs Accessibility")
            : explainCapability(method);
    };
    result["guid"] = guid;
    result["part"] = part;
    result["text"] = text;
    result["fromMe"] = fromMe;
    result["myReaction"] = myReaction;
    if (!glyphs.isEmpty())
        result["glyphs"] = glyphs;
    result["react"] = capability(key("react"));
    result["reactAvailable"] = !refuses(key("react"));
    result["reactNote"] = note(key("react"));
    result["reply"] = capability(key("reply"));
    result["replyAvailable"] = !refuses(key("reply"));
    result["replyNote"] = note(key("reply"));
    result["replyWhyNot"] = explainCapability(key("reply"));
    const bool canEdit = fromMe && !text.isEmpty() && editLeft > 0 && editsLeft > 0;
    result["canEdit"] = canEdit && !refuses(key("edit"));
    result["showEdit"] = fromMe && !text.isEmpty() && !whatsApp; // Messages' rules; not built for WhatsApp
    result["editNote"] = !canEdit ? (editsLeft <= 0 ? tr("no edits left") : tr("15 minutes have passed"))
        : refuses(key("edit")) ? note(key("edit"))
        : tr("%1 min left · %n edits left", "", editsLeft).arg((editLeft + 59) / 60);
    result["editWhyNot"] = !canEdit ? tr("Messages allows edits for 15 minutes, 5 times.") : explainCapability(key("edit"));
    const bool canUnsend = fromMe && unsendLeft > 0;
    result["canUnsend"] = canUnsend && !refuses(key("unsend"));
    result["showUnsend"] = fromMe && !whatsApp;
    result["unsendNote"] = !canUnsend ? tr("2 minutes have passed")
        : refuses(key("unsend")) ? note(key("unsend"))
        : tr("%1 left").arg(durationText(double(unsendLeft)));
    result["unsendWhyNot"] = !canUnsend ? tr("Messages allows unsending for 2 minutes.") : explainCapability(key("unsend"));
    QStringList receipt;
    if (fromMe) {
        const QDateTime delivered = parseTime(m.value("delivered").toString()), read = parseTime(m.value("read").toString());
        // WhatsApp keeps whether, not when: its receipts carry the sent time.
        if (whatsApp && read.isValid())
            receipt << tr("Sent %1").arg(shortTime(parseTime(m.value("sent").toString()))) << tr("Read");
        else if (whatsApp && delivered.isValid())
            receipt << tr("Sent %1").arg(shortTime(parseTime(m.value("sent").toString()))) << tr("Delivered");
        else {
            if (delivered.isValid())
                receipt << tr("Delivered %1").arg(shortTime(delivered));
            if (read.isValid())
                receipt << tr("Read %1").arg(shortTime(read));
        }
        if (receipt.isEmpty())
            receipt << tr("Sent %1").arg(shortTime(parseTime(m.value("sent").toString())));
    } else {
        receipt << tr("Received %1").arg(shortTime(parseTime(m.value("sent").toString())));
    }
    result["receipt"] = receipt.join(" · ");
    return result;
}

QString Backend::lastEditable() const {
    const QList<QJsonObject> messages = m_store->messages(m_currentChat, 30);
    for (auto it = messages.crbegin(); it != messages.crend(); ++it)
        if (it->value("from_me").toBool())
            return messageActions(it->value("guid").toString()).value("canEdit").toBool() ? it->value("guid").toString()
                                                                                          : QString();
    return {};
}

void Backend::openAttachment(const QString &guid) {
    QString mime;
    for (const QVariantMap &row : m_threadModel->rows())
        for (const QVariant &value : row.value("attachments").toList())
            if (value.toMap().value("guid").toString() == guid)
                mime = value.toMap().value("mime").toString();
    // HEIC and other Apple formats open as a JPEG banterd converts.
    const bool convert = mime == "image/heic" || mime == "image/heif" || mime == "image/tiff";
    setNotice(tr("Opening…"));
    fetchAttachment(guid, convert ? "jpeg" : "original", [this](const QString &path) {
        if (path.isEmpty()) {
            setNotice(tr("Couldn't download the attachment."));
            return;
        }
        setNotice({});
        QDesktopServices::openUrl(QUrl::fromLocalFile(path));
    });
}

void Backend::viewAttachment(const QString &guid) {
    QString mime;
    for (const QVariantMap &row : m_threadModel->rows())
        for (const QVariant &value : row.value("attachments").toList())
            if (value.toMap().value("guid").toString() == guid)
                mime = value.toMap().value("mime").toString();
    // Qt reads JPEG, PNG, GIF and WebP; banterd converts the rest (HEIC, TIFF).
    // Videos come as they are, for the lightbox's player.
    const bool native = mime == "image/jpeg" || mime == "image/png" || mime == "image/gif" || mime == "image/webp"
        || mime.startsWith("video/");
    fetchAttachment(guid, native ? "original" : "jpeg", [this, guid](const QString &path) {
        if (!path.isEmpty())
            emit attachmentViewable(guid, QUrl::fromLocalFile(path).toString());
    });
}

void Backend::copyText(const QString &text) {
    // The thread shows "Copied" beside the message itself.
    QGuiApplication::clipboard()->setText(text);
}

// New messages -----------------------------------------------------------------

QString Backend::normalizeHandle(const QString &raw) {
    QString s = raw.trimmed();
    for (const QString &scheme : {QStringLiteral("tel:"), QStringLiteral("mailto:"), QStringLiteral("sms:"), QStringLiteral("imessage:")})
        if (s.startsWith(scheme, Qt::CaseInsensitive))
            s = s.mid(scheme.size());
    if (s.isEmpty())
        return {};
    if (s.contains('@')) {
        const QStringList halves = s.split('@');
        static const QRegularExpression bad("[\\s,;]");
        if (halves.size() != 2 || halves[0].isEmpty() || !halves[1].contains('.') || halves[1].startsWith('.')
            || halves[1].endsWith('.') || bad.match(s).hasMatch())
            return {};
        return s.toLower();
    }
    static const QRegularExpression phone("^\\+?[0-9 ().\\-\\x{00A0}]+$");
    if (!phone.match(s).hasMatch())
        return {};
    QString digits;
    for (const QChar c : s)
        if (c.isDigit())
            digits += c;
    if (s.startsWith('+'))
        return digits.size() >= 7 && digits.size() <= 15 ? "+" + digits : QString();
    if (digits.size() >= 3 && digits.size() <= 6)
        return digits;
    if (digits.size() == 10)
        return "+1" + digits;
    if (digits.size() == 11 && digits.startsWith('1'))
        return "+" + digits;
    if (digits.size() > 11 && digits.size() <= 15)
        return "+" + digits;
    return {};
}

QString Backend::handleKey(const QString &handle) {
    if (handle.contains('@'))
        return handle.trimmed().toLower();
    QString digits;
    for (const QChar c : handle)
        if (c.isDigit())
            digits += c;
    return digits.size() > 10 ? digits.right(10) : digits;
}

QString Backend::knownChatWith(const QStringList &handles) const {
    QSet<QString> want;
    for (const QString &h : handles)
        want.insert(handleKey(h));
    if (want.isEmpty())
        return {};
    // The mirror lists chats newest first, so the first match is the one in use.
    for (const QJsonObject &chat : m_store->chats()) {
        if (chat.value("is_group").toBool() != (want.size() > 1))
            continue;
        QSet<QString> have;
        for (const auto &p : chat.value("participants").toArray())
            have.insert(handleKey(p.toObject().value("handle").toString()));
        if (have == want)
            return chat.value("chat").toString();
    }
    return {};
}

QVariantList Backend::recipients() const {
    QVariantList list;
    for (const QVariantMap &r : m_recipients)
        list << r;
    return list;
}

QString Backend::newChatKey() const {
    QStringList keys;
    for (const QVariantMap &r : m_recipients)
        keys << handleKey(r.value("handle").toString());
    keys.sort();
    return "new:" + keys.join(',');
}

void Backend::startCompose() {
    if (!m_composing)
        m_beforeCompose = m_currentChat.startsWith("new:") ? QString() : m_currentChat;
    m_composing = true;
    m_recipients.clear();
    m_recipientQuery.clear();
    m_contactMatches.clear();
    setCurrentChat({});
    emit composeChanged();
    buildSuggestions();
}

void Backend::cancelCompose() {
    const QString back = m_beforeCompose;
    m_beforeCompose.clear();
    openChat(back);
}

void Backend::updateComposeTarget() {
    QStringList handles;
    for (const QVariantMap &r : m_recipients)
        handles << r.value("handle").toString();
    const int generation = ++m_findGeneration;
    if (handles.isEmpty()) {
        setCurrentChat({});
        return;
    }
    const QString known = knownChatWith(handles);
    setCurrentChat(known.isEmpty() ? newChatKey() : known);
    rebuildCurrentInfo();
    // The Mac knows every chat, not just the ones mirrored here.
    if (!known.isEmpty() || !m_live)
        return;
    m_connection->request("chats.find", {{"to", QJsonArray::fromStringList(handles)}},
                          [this, generation](const QJsonValue &result, const RpcError &error) {
                              if (!error.isNull() || generation != m_findGeneration || !m_composing)
                                  return;
                              const QJsonObject chat = result.toObject().value("chat").toObject();
                              if (chat.value("chat").toString().isEmpty())
                                  return;
                              m_store->upsertChat(chat);
                              setCurrentChat(chat.value("chat").toString());
                          });
}

QString Backend::addRecipient(const QString &raw, const QString &name) {
    const QString handle = normalizeHandle(raw);
    if (handle.isEmpty())
        return tr("“%1” isn't a phone number or email.").arg(raw.trimmed());
    for (const QVariantMap &r : m_recipients)
        if (handleKey(r.value("handle").toString()) == handleKey(handle))
            return {};
    QVariantMap recipient{{"handle", handle}, {"name", name}, {"contactId", QString()}, {"photoHash", QString()}};
    // Who it is, when banter knows: from a chat's participants or Contacts.
    for (const QVariant &value : m_suggestions) {
        const QVariantMap s = value.toMap();
        if (handleKey(s.value("handle").toString()) == handleKey(handle) && !s.value("name").toString().isEmpty()) {
            recipient["name"] = s.value("name");
            recipient["contactId"] = s.value("contactId");
            recipient["photoHash"] = s.value("photoHash");
            break;
        }
    }
    if (recipient.value("name").toString().isEmpty()) {
        for (const QJsonObject &chat : m_store->chats())
            for (const auto &p : chat.value("participants").toArray()) {
                const QJsonObject person = p.toObject();
                if (handleKey(person.value("handle").toString()) == handleKey(handle) && !person.value("name").toString().isEmpty()) {
                    recipient["name"] = person.value("name").toString();
                    recipient["contactId"] = person.value("contact_id").toString();
                    recipient["photoHash"] = person.value("photo_hash").toString();
                }
            }
    }
    m_recipients << recipient;
    m_recipientQuery.clear();
    emit composeChanged();
    updateComposeTarget();
    buildSuggestions();
    return {};
}

void Backend::removeRecipient(int index) {
    if (m_recipients.isEmpty())
        return;
    if (index < 0 || index >= m_recipients.size())
        index = int(m_recipients.size()) - 1;
    m_recipients.removeAt(index);
    emit composeChanged();
    updateComposeTarget();
    buildSuggestions();
}

void Backend::searchRecipients(const QString &query) {
    m_recipientQuery = query;
    m_contactMatches.clear();
    buildSuggestions();
    const QString q = query.trimmed();
    if (!m_live || q.size() < 2)
        return;
    const int generation = ++m_recipientGeneration;
    m_connection->request("contacts.search", {{"query", q}, {"limit", 8}},
                          [this, generation](const QJsonValue &result, const RpcError &error) {
                              if (!error.isNull() || generation != m_recipientGeneration)
                                  return;
                              m_contactMatches.clear();
                              for (const auto &value : result.toObject().value("contacts").toArray()) {
                                  const QJsonObject c = value.toObject();
                                  for (const auto &h : c.value("handles").toArray())
                                      m_contactMatches << QVariantMap{{"handle", h.toString()},
                                                                      {"name", c.value("name").toString()},
                                                                      {"contactId", c.value("contact_id").toString()},
                                                                      {"photoHash", c.value("photo_hash").toString()}};
                              }
                              buildSuggestions();
                          });
}

void Backend::buildSuggestions() {
    QVariantList list;
    QSet<QString> seen;
    for (const QVariantMap &r : m_recipients)
        seen.insert(handleKey(r.value("handle").toString()));
    const QString q = m_recipientQuery.trimmed();
    const QString needle = Store::normalize(q);
    QString qDigits;
    for (const QChar c : q)
        if (c.isDigit())
            qDigits += c;
    static const QRegularExpression letter("\\p{L}");
    const bool numeric = qDigits.size() >= 3 && !letter.match(q).hasMatch();
    auto matches = [&](const QString &name, const QString &handle) {
        if (needle.isEmpty())
            return true;
        if (Store::normalize(name).contains(needle) || Store::normalize(handle).contains(needle))
            return true;
        QString digits;
        for (const QChar c : handle)
            if (c.isDigit())
                digits += c;
        return numeric && digits.contains(qDigits);
    };
    auto add = [&](const QString &handle, const QString &name, const QString &contactId, const QString &photoHash) {
        const QString key = handleKey(handle);
        if (key.isEmpty() || seen.contains(key) || list.size() >= 8)
            return;
        seen.insert(key);
        list << QVariantMap{{"handle", handle}, {"name", name}, {"contactId", contactId}, {"photoHash", photoHash},
                            {"photo", photoFor(contactId, {}, photoHash)}, {"raw", false},
                            {"glyph", name.isEmpty() ? QStringLiteral("?") : name.left(1).toUpper()}};
    };
    // A number or email typed out comes first, as Messages offers it.
    const QString typed = normalizeHandle(q);
    if (!typed.isEmpty() && !seen.contains(handleKey(typed))) {
        QString known;
        for (const QJsonObject &chat : m_store->chats())
            for (const auto &p : chat.value("participants").toArray())
                if (known.isEmpty() && handleKey(p.toObject().value("handle").toString()) == handleKey(typed))
                    known = p.toObject().value("name").toString();
        list << QVariantMap{{"handle", typed}, {"name", known}, {"contactId", QString()}, {"photoHash", QString()},
                            {"photo", QString()}, {"raw", known.isEmpty()}, {"glyph", QStringLiteral("+")}};
        seen.insert(handleKey(typed));
    }
    // People from the chats banter knows, most recent first, then Contacts.
    for (const QJsonObject &chat : m_store->chats())
        for (const auto &p : chat.value("participants").toArray()) {
            const QJsonObject person = p.toObject();
            const QString name = person.value("name").toString();
            const QString handle = person.value("handle").toString();
            if (name.isEmpty() && needle.isEmpty())
                continue; // unknown numbers only when asked for
            if (matches(name, handle))
                add(handle, name, person.value("contact_id").toString(), person.value("photo_hash").toString());
        }
    for (const QVariantMap &c : m_contactMatches)
        add(c.value("handle").toString(), c.value("name").toString(), c.value("contactId").toString(), c.value("photoHash").toString());
    if (needle.isEmpty())
        while (list.size() > 6)
            list.removeLast();
    m_suggestions = list;
    emit suggestionsChanged();
}

QString Backend::sendCompose(const QString &text) {
    const QString trimmed = text.trimmed();
    if (trimmed.isEmpty())
        return {};
    if (m_recipients.isEmpty())
        return tr("Add someone to send to first.");
    if (!m_currentChat.isEmpty() && !m_currentChat.startsWith("new:")) {
        // They already have a chat: this is a plain message in it.
        const QString error = sendTextTo(m_currentChat, trimmed);
        if (error.isEmpty()) {
            m_composing = false;
            m_recipients.clear();
            emit composeChanged();
        }
        return error;
    }
    QStringList handles;
    for (const QVariantMap &r : m_recipients)
        handles << r.value("handle").toString();
    const QString key = newChatKey();
    setCurrentChat(key);
    const QString error = enqueue("chat.create", key, {{"to", QJsonArray::fromStringList(handles)}, {"text", trimmed}});
    if (error.isEmpty()) {
        // Picking is over: the header shows who it's to until the chat lands.
        m_composing = false;
        m_suggestions.clear();
        emit composeChanged();
        emit suggestionsChanged();
        rebuildCurrentInfo();
    }
    return error;
}

QString Backend::describeCreateError(const OutboxItem &item, const RpcError &error) const {
    const QString reason = error.data.value("reason").toString();
    if (reason == "not_imessage")
        return tr("Not everyone here has iMessage. ↵ on it to send as a text message.");
    if (reason == "draft_open")
        return tr("Messages on %1 has a New Message open. Send or delete it there, then ↵ to retry.").arg(m_config.host);
    if (reason == "not_registered") {
        const QJsonArray to = item.params.value("to").toArray();
        QStringList who;
        for (const auto &index : error.data.value("unreachable").toArray()) {
            const QString handle = to.at(index.toInt()).toString();
            QString name = handle;
            for (const QVariantMap &r : m_recipients)
                if (handleKey(r.value("handle").toString()) == handleKey(handle) && !r.value("name").toString().isEmpty())
                    name = r.value("name").toString();
            who << name;
        }
        return tr("Messages can't reach %1 by iMessage or text message.").arg(who.join(", "));
    }
    return error.message.isEmpty() ? tr("Messages refused it.") : error.message;
}

// Photos and attachments ----------------------------------------------------

void Backend::fetchPhoto(const QString &contactId, const QString &chat, const QString &hash) const {
    if (!m_live || hash.isEmpty() || m_photoRequests.contains(hash))
        return;
    m_photoRequests.insert(hash);
    auto *self = const_cast<Backend *>(this);
    m_connection->request(
        "contact.photo",
        {{"contact_id", contactId.isEmpty() ? QJsonValue() : QJsonValue(contactId)},
         {"chat", chat.isEmpty() ? QJsonValue() : QJsonValue(chat)},
         {"size", "thumb"},
         {"known_hash", QJsonValue()}},
        [self, hash](const QJsonValue &result, const RpcError &error) {
            if (!error.isNull()) {
                if (error.kind == "disconnected" || error.kind == "timeout")
                    self->m_photoRequests.remove(hash);
                return;
            }
            const QJsonObject object = result.toObject();
            if (object.value("status").toString() != "ok")
                return;
            const QString actual = object.value("hash").toString(hash);
            const QString path = self->m_cache->storePhoto(
                actual, object.value("mime").toString("image/jpeg"),
                QByteArray::fromBase64(object.value("data").toString().toLatin1()));
            if (path.isEmpty())
                return;
            if (actual != hash)
                self->m_photoAliases.insert(hash, actual);
            self->scheduleRebuild();
        },
        30000);
}

void Backend::fetchAttachment(const QString &guid, const QString &variant,
                              std::function<void(const QString &)> done) const {
    const QString cached = m_cache->attachment(guid, variant);
    if (!cached.isEmpty()) {
        if (done)
            done(cached);
        return;
    }
    const QString key = guid + "|" + variant;
    if (m_downloads.contains(key)) {
        if (done)
            m_downloads[key].waiters << done;
        return;
    }
    if (!m_live) {
        if (done)
            done({});
        return;
    }
    Download download;
    download.variant = variant;
    if (done)
        download.waiters << done;
    m_downloads.insert(key, download);
    QFile::remove(m_cache->partialPath(guid, variant));
    fetchChunk(guid, variant, 0);
}

void Backend::fetchChunk(const QString &guid, const QString &variant, qint64 offset) const {
    auto *self = const_cast<Backend *>(this);
    const QString key = guid + "|" + variant;
    auto finish = [self, key, guid](const QString &path) {
        const Download download = self->m_downloads.take(key);
        for (const auto &waiter : download.waiters)
            waiter(path);
        if (!path.isEmpty())
            self->scheduleRebuild();
        Q_UNUSED(guid);
    };
    m_connection->request(
        "attachment.get", {{"guid", guid}, {"variant", variant}, {"offset", offset}},
        [self, key, guid, variant, offset, finish](const QJsonValue &result, const RpcError &error) {
            if (!error.isNull()) {
                QFile::remove(self->m_cache->partialPath(guid, variant));
                finish({});
                return;
            }
            const QJsonObject object = result.toObject();
            if (offset == 0) {
                self->m_downloads[key].mime = object.value("mime").toString();
                self->m_downloads[key].sha256 = object.value("sha256").toString();
            }
            const QByteArray data = QByteArray::fromBase64(object.value("data").toString().toLatin1());
            QFile partial(self->m_cache->partialPath(guid, variant));
            if (!partial.open(QIODevice::ReadWrite) || partial.size() != offset || !partial.seek(offset)
                || partial.write(data) != data.size()) {
                partial.remove();
                finish({});
                return;
            }
            partial.close();
            if (object.value("done").toBool() || data.isEmpty()) {
                const Download download = self->m_downloads.value(key);
                finish(self->m_cache->commitAttachment(guid, variant, download.mime, download.sha256));
                return;
            }
            self->fetchChunk(guid, variant, offset + data.size());
        },
        60000);
}

// Notifications ---------------------------------------------------------------

void Backend::notifyIncoming(const QJsonObject &incoming) {
    const QJsonObject message = Store::withoutPluginPayloads(incoming);
    const QString chatGuid = message.value("chat").toString();
    if (m_windowActive && chatGuid == m_currentChat)
        return;
    if (message.value("kind").toString("message") != "message")
        return;
    const QJsonObject chat = m_store->chat(chatGuid);
    const QJsonObject sender = message.value("sender").toObject();
    Notifier::Note note;
    note.chat = chatGuid;
    note.guid = message.value("guid").toString();
    note.summary = chat.value("is_group").toBool()
        ? tr("%1 · %2").arg(nameOf(sender), chat.value("name").toString())
        : nameOf(sender);
    note.body = previewOf(message, chat, false);
    const QString photo = m_cache->photo(m_photoAliases.value(sender.value("photo_hash").toString(),
                                                              sender.value("photo_hash").toString()));
    note.image = photo;
    note.actions = QStringList{"default", tr("Open"), "reply", tr("Reply")};
    if (!refuses(capabilityKey("react", chatGuid)))
        note.actions << "like" << "👍";
    if (!refuses(capabilityKey("chat.markRead", chatGuid)))
        note.actions << "read" << tr("Mark read");
    m_notifier->show(note);
}

void Backend::notifyReaction(const QJsonObject &message, const QJsonObject &reaction) {
    const QString chatGuid = message.value("chat").toString();
    if (m_windowActive && chatGuid == m_currentChat)
        return;
    const QJsonObject chat = m_store->chat(chatGuid);
    const QJsonObject sender = reaction.value("sender").toObject();
    QJsonObject target{{"guid", message.value("guid")}, {"from_me", true}};
    QStringList texts;
    for (const auto &value : message.value("parts").toArray()) {
        const QJsonObject part = value.toObject();
        if (part.value("kind").toString() == "text")
            texts << part.value("text").toString();
        else if (!target.contains("mime"))
            target["mime"] = part.value("attachment").toObject().value("mime");
    }
    target["text"] = texts.join(' ');
    Notifier::Note note;
    note.chat = chatGuid;
    note.guid = message.value("guid").toString();
    note.summary = chat.value("is_group").toBool()
        ? tr("%1 · %2").arg(nameOf(sender), chat.value("name").toString())
        : nameOf(sender);
    note.body = reactionPreview(reaction, target, chat, false);
    note.image = m_cache->photo(m_photoAliases.value(sender.value("photo_hash").toString(),
                                                     sender.value("photo_hash").toString()));
    note.actions = QStringList{"default", tr("Open"), "reply", tr("Reply")};
    m_notifier->show(note);
}

void Backend::onNotificationAction(const QString &chat, const QString &guid, const QString &key) {
    if (key == "default") {
        openChat(chat);
        emit showChat(chat);
    } else if (key == "reply") {
        emit quickReplyRequested(chat);
    } else if (key == "like") {
        react(guid, 0, "like");
    } else if (key == "read") {
        m_markReadFailures.remove(chat); // asked for by hand: tried again
        markRead(chat);
    }
}

void Backend::setNotice(const QString &notice) {
    if (notice == m_notice)
        return;
    m_notice = notice;
    emit noticeChanged();
}

void Backend::dismissNotice() {
    setNotice({});
}

QVariantMap Backend::quickReplyTarget(const QString &requested) const {
    QString chatGuid = requested;
    if (chatGuid.isEmpty()) {
        for (const QVariantMap &row : m_chatModel->rows())
            if (row.value("unread").toInt() > 0) {
                chatGuid = row.value("guid").toString();
                break;
            }
    }
    if (chatGuid.isEmpty() && !m_chatModel->rows().isEmpty())
        chatGuid = m_chatModel->rows().first().value("guid").toString();
    const QJsonObject chat = m_store->chat(chatGuid);
    if (chat.isEmpty())
        return {};
    QString last;
    const QList<QJsonObject> messages = m_store->messages(chatGuid, 20);
    for (auto it = messages.crbegin(); it != messages.crend(); ++it)
        if (!it->value("from_me").toBool() && it->value("kind").toString("message") == "message") {
            last = previewOf(*it, chat, true);
            break;
        }
    if (last.isEmpty())
        last = previewOf(chat.value("last_message").toObject(), chat, true);
    return {{"chat", chatGuid}, {"name", chat.value("name").toString()}, {"last", last},
            {"service", chat.value("service").toString("iMessage")}};
}

// Search ---------------------------------------------------------------------

void Backend::search(const QString &query, bool onlyCurrentChat) {
    const int generation = ++m_searchGeneration;
    m_searchQuery = query;
    const QString needle = Store::normalize(query.trimmed());
    const QString scope = onlyCurrentChat ? m_currentChat : QString();

    auto highlight = [needle](const QString &text) {
        const QString normalized = Store::normalize(text);
        const qsizetype at = normalized.size() == text.size() ? normalized.indexOf(needle) : -1;
        if (needle.isEmpty() || at < 0)
            return text.toHtmlEscaped();
        return text.left(at).toHtmlEscaped() + "<b>" + text.mid(at, needle.size()).toHtmlEscaped() + "</b>"
            + text.mid(at + needle.size()).toHtmlEscaped();
    };

    auto build = [this, needle, scope, highlight] {
        QVariantList people, messages;
        if (!needle.isEmpty() && scope.isEmpty()) {
            for (const QJsonObject &chat : m_store->chats()) {
                bool match = Store::normalize(chat.value("name").toString()).contains(needle);
                for (const auto &p : chat.value("participants").toArray())
                    match = match || Store::normalize(p.toObject().value("name").toString()).contains(needle);
                if (!match)
                    continue;
                QVariantMap row = chatRow(chat);
                row["html"] = highlight(chat.value("name").toString());
                row["detail"] = tr("last message %1").arg(formatListTime(chat.value("last_message").toObject().value("sent").toString()));
                people << row;
                if (people.size() == 5)
                    break;
            }
        }
        for (const QJsonObject &m : m_store->search(needle, scope, 40)) {
            const QJsonObject chat = m_store->chat(m.value("chat").toString());
            QString prefix;
            if (m.value("from_me").toBool())
                prefix = tr("You") + ": ";
            else if (chat.value("is_group").toBool())
                prefix = firstName(nameOf(m.value("sender").toObject())) + ": ";
            const QString text = Store::messageText(m).simplified();
            const QDateTime sent = parseTime(m.value("sent").toString());
            messages << QVariantMap{{"chat", m.value("chat").toString()},
                                    {"guid", m.value("guid").toString()},
                                    {"title", chat.value("name").toString()},
                                    {"html", prefix.toHtmlEscaped() + highlight(text)},
                                    {"time", sent.date() == now().toLocalTime().date() ? formatDayDivider(sent)
                                                                                         : formatListTime(m.value("sent").toString())}};
        }
        m_peopleResults = people;
        m_messageResults = messages;
        emit searchChanged();
    };
    build();

    // banterd searches all of chat.db, not just what's mirrored here; its
    // matches join the mirror so they're there offline next time.
    if (m_live && needle.size() >= 2) {
        m_connection->request("messages.search",
                              {{"query", query.trimmed()},
                               {"chat", scope.isEmpty() ? QJsonValue() : QJsonValue(scope)},
                               {"limit", 50}},
                              [this, generation, build](const QJsonValue &result, const RpcError &error) {
                                  if (!error.isNull() || generation != m_searchGeneration)
                                      return;
                                  for (const auto &m : result.toObject().value("messages").toArray())
                                      m_store->upsertMessage(m.toObject());
                                  build();
                              });
    }
}

int Backend::jumpTo(const QString &chat, const QString &guid) {
    openChat(chat);
    const QJsonObject message = m_store->message(guid);
    if (message.isEmpty())
        return -1;
    for (int attempt = 0; attempt < 8; ++attempt) {
        rebuildThread();
        const int index = m_threadModel->indexOf("m:" + guid);
        if (index >= 0)
            return index;
        if (m_threadLimit >= m_store->messageCount(chat))
            break;
        m_threadLimit *= 2;
    }
    return -1;
}

// First run --------------------------------------------------------------------

bool Backend::setupDone() const {
    return m_store->meta("setup_done") == "1";
}

void Backend::finishSetup() {
    m_store->setMeta("setup_done", "1");
    emit setupChanged();
}

bool Backend::askToConnect() const {
    return !setupDone() && m_store->meta("connect_approved") != "1" && m_connection->state() == Connection::Stopped;
}

void Backend::checkAgain() {
    if (askToConnect()) {
        m_store->setMeta("connect_approved", "1");
        m_connection->start();
        emit setupChanged();
        return;
    }
    if (!m_connection->isOpen())
        m_connection->retryNow();
    else
        refreshChats();
}

QVariantList Backend::checks() const {
    QVariantList list;
    const QString error = m_connection->lastError();
    const bool open = m_connection->isOpen() || m_live;
    const bool failing = m_connection->state() == Connection::Waiting;
    const bool missing = error.contains("command not found") || error.contains("No such file");

    auto item = [](const QString &title, const QString &state, const QString &value = {}, const QString &detail = {}) {
        return QVariantMap{{"title", title}, {"state", state}, {"value", value}, {"detail", detail}};
    };

    if (askToConnect())
        list << item(tr("Connect to %1 over SSH").arg(m_config.host), "waiting", {},
                     tr("banter runs “banterd serve” on %1 and reads Messages from there. Nothing connects until you press ↵.")
                         .arg(m_config.host));
    else if (m_everOpened)
        list << item(tr("Reach %1 over SSH").arg(m_config.host), "done", tr("%1 ms").arg(m_connection->helloMilliseconds()));
    else if (failing && !missing)
        list << item(tr("Reach %1 over SSH").arg(m_config.host), "failed", {}, error);
    else
        list << item(tr("Reach %1 over SSH").arg(m_config.host), missing ? "done" : "waiting", {},
                     missing ? QString() : tr("Connecting…"));

    const QString server = m_store->meta("server").section('/', 1);
    if (m_everOpened)
        list << item(tr("banterd %1 installed").arg(server), "done", m_store->meta("macos").isEmpty() ? QString()
                                                                                                    : "macOS " + m_store->meta("macos"));
    else if (missing)
        list << item(tr("Install banterd"), "failed", {},
                     tr("%1 has no banterd on its PATH. Install it there, then check again; the README says how.").arg(m_config.host));
    else
        list << item(tr("banterd installed"), "next");

    if (m_setupError == "no_db_access")
        list << item(tr("Read Messages history"), "failed", {},
                     tr("Give sshd Full Disk Access on %1: System Settings › Privacy & Security › Full Disk Access › sshd-keygen-wrapper.").arg(m_config.host));
    else if (m_chatsKnown >= 0)
        list << item(tr("Read Messages history"), "done",
                     m_chatsMore ? tr("%1+ chats").arg(QLocale().toString(m_chatsKnown)) : tr("%n chats", "", m_chatsKnown));
    else
        list << item(tr("Read Messages history"), open ? "waiting" : "next");

    auto capabilityItem = [&](const QString &title, const QString &method, const QString &grantDetail) {
        if (!open)
            return item(title, "next");
        const QString state = capability(method);
        if (state == "ok")
            return item(title, "done");
        if (state == "not_built")
            return item(title, "next", tr("not built"), tr("banterd doesn't do this yet. Reading and plain messages work without it."));
        if (state == "no_grant")
            return item(title, "waiting", tr("waiting"), grantDetail);
        if (state == "locked")
            return item(title, "waiting", tr("locked"), tr("Unlock %1's screen.").arg(m_config.host));
        // banterd reports sends `unknown` while the Mac's screen is locked: it
        // still tries them and confirms each against chat.db, and they go.
        if (state == "unknown" && method.startsWith("send."))
            return item(title, "done", tr("screen locked"),
                        tr("%1 is locked. banterd still sends, and banter shows each as sent only once it's in Messages.").arg(m_config.host));
        return item(title, "waiting", tr("waiting"), explainCapability(method));
    };
    list << capabilityItem(tr("Send through Messages"), "send.text",
                           tr("On %1, click OK on “banterd wants to control Messages”. The prompt is waiting there now.").arg(m_config.host));
    // Rich actions are optional: reading and sending work without them, so
    // they never hold the first-run screen.
    QVariantMap rich = capabilityItem(tr("Tapbacks, replies, edits, read"), "react",
                           tr("Turn on banterd in System Settings › Privacy & Security › Accessibility on %1. If it's already on, remove it with − and run banterd grants there again.").arg(m_config.host));
    rich.insert("optional", true);
    list << rich;
    return list;
}
