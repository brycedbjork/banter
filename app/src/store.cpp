#include "store.h"

#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSqlError>
#include <QSqlQuery>
#include <QUuid>

namespace {

QJsonObject parse(const QByteArray &json) {
    return QJsonDocument::fromJson(json).object();
}

QByteArray compact(const QJsonObject &object) {
    return QJsonDocument(object).toJson(QJsonDocument::Compact);
}

} // namespace

QJsonObject Store::withoutPluginPayloads(QJsonObject message) {
    // A link's preview travels as `.pluginPayloadAttachment` files that only
    // Messages' own plugins read. Messages shows the link, not the files, so
    // banter drops them and keeps the link's text.
    const QJsonArray parts = message.value("parts").toArray();
    QJsonArray kept;
    for (const QJsonValue &part : parts) {
        const QJsonObject p = part.toObject();
        if (p.value("kind").toString() == "attachment"
            && p.value("attachment").toObject().value("name").toString().endsWith(".pluginPayloadAttachment"))
            continue;
        kept.append(p);
    }
    if (kept.size() != parts.size())
        message["parts"] = kept;
    return message;
}

Store::Store(const QString &path, QObject *parent)
    : QObject(parent), m_path(path), m_name("banter-" + QUuid::createUuid().toString(QUuid::WithoutBraces)) {
    QDir().mkpath(QFileInfo(path).absolutePath());
    QSqlDatabase db = QSqlDatabase::addDatabase("QSQLITE", m_name);
    db.setDatabaseName(path);
    if (!db.open()) {
        qWarning("banter: can't open %s: %s", qPrintable(path), qPrintable(db.lastError().text()));
        return;
    }
    // WAL lets a quick-reply process read while the main window writes.
    exec("PRAGMA journal_mode=WAL");
    exec("PRAGMA synchronous=NORMAL");
    m_open = exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
        && exec("CREATE TABLE IF NOT EXISTS chats (guid TEXT PRIMARY KEY, json TEXT NOT NULL, activity TEXT, "
                "local_pinned INTEGER NOT NULL DEFAULT 0)")
        && exec("CREATE TABLE IF NOT EXISTS messages (guid TEXT PRIMARY KEY, chat TEXT NOT NULL, rowid_mac INTEGER, "
                "sent TEXT, json TEXT NOT NULL, search TEXT)")
        && exec("CREATE INDEX IF NOT EXISTS messages_chat ON messages (chat, rowid_mac)")
        && exec("CREATE INDEX IF NOT EXISTS messages_chat_sent ON messages (chat, sent, rowid_mac)")
        && exec("CREATE TABLE IF NOT EXISTS outbox (client_id TEXT PRIMARY KEY, seq INTEGER, chat TEXT, method TEXT, "
                "params TEXT, state TEXT, error TEXT, created TEXT)");
    // Threads were mirrored a page at a time in ROWID order, which skips recent messages in
    // chats whose history Messages in iCloud synced down later. Mirrored in time order now:
    // the old copy goes once, and each chat fills in again as it opens.
    if (m_open && meta("message_order") != "time") {
        exec("DELETE FROM messages");
        setMeta("message_order", "time");
    }
}

Store::~Store() {
    {
        QSqlDatabase db = QSqlDatabase::database(m_name, false);
        db.close();
    }
    QSqlDatabase::removeDatabase(m_name);
}

bool Store::exec(const QString &sql) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    if (!query.exec(sql)) {
        qWarning("banter: %s: %s", qPrintable(sql.left(60)), qPrintable(query.lastError().text()));
        return false;
    }
    return true;
}

QString Store::meta(const QString &key) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("SELECT value FROM meta WHERE key = ?");
    query.addBindValue(key);
    return query.exec() && query.next() ? query.value(0).toString() : QString();
}

void Store::setMeta(const QString &key, const QString &value) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value");
    query.addBindValue(key);
    query.addBindValue(value);
    query.exec();
}

void Store::reset() {
    exec("DELETE FROM chats");
    exec("DELETE FROM messages");
    // Writes owed to the old database name chats that may not exist any more.
    exec("DELETE FROM outbox");
    exec("DELETE FROM meta WHERE key IN ('cursor', 'db_id', 'synced')");
    emit chatsChanged();
    emit messagesChanged({});
    emit outboxChanged();
}

void Store::upsertChat(const QJsonObject &incoming) {
    QJsonObject chat = incoming;
    if (chat.value("last_message").isObject())
        chat["last_message"] = withoutPluginPayloads(chat.value("last_message").toObject());
    const QString guid = chat.value("chat").toString();
    if (guid.isEmpty())
        return;
    // What orders the list: the later of the last message and the last reaction,
    // as Messages and WhatsApp order theirs.
    QString activity = chat.value("last_message").toObject().value("sent").toString();
    activity = qMax(activity, chat.value("last_activity").toString());
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("INSERT INTO chats (guid, json, activity) VALUES (?, ?, ?) "
                  "ON CONFLICT(guid) DO UPDATE SET json = excluded.json, activity = excluded.activity");
    query.addBindValue(guid);
    query.addBindValue(compact(chat));
    query.addBindValue(activity);
    query.exec();
    emit chatsChanged();
}

QList<QJsonObject> Store::chats() const {
    QList<QJsonObject> result;
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.exec("SELECT json, local_pinned FROM chats ORDER BY activity DESC");
    while (query.next()) {
        QJsonObject chat = parse(query.value(0).toByteArray());
        if (query.value(1).toInt())
            chat["local_pinned"] = true;
        result << chat;
    }
    return result;
}

QJsonObject Store::chat(const QString &guid) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("SELECT json, local_pinned FROM chats WHERE guid = ?");
    query.addBindValue(guid);
    if (!query.exec() || !query.next())
        return {};
    QJsonObject chat = parse(query.value(0).toByteArray());
    if (query.value(1).toInt())
        chat["local_pinned"] = true;
    return chat;
}

void Store::setLocalPinned(const QString &guid, bool pinned) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("UPDATE chats SET local_pinned = ? WHERE guid = ?");
    query.addBindValue(pinned ? 1 : 0);
    query.addBindValue(guid);
    query.exec();
    emit chatsChanged();
}

bool Store::localPinned(const QString &guid) const {
    return chat(guid).value("local_pinned").toBool();
}

QString Store::messageText(const QJsonObject &message) {
    QStringList texts;
    for (const auto &part : message.value("parts").toArray()) {
        const QJsonObject p = part.toObject();
        if (p.value("kind").toString() == "text")
            texts << p.value("text").toString();
        else if (p.contains("attachment"))
            texts << p.value("attachment").toObject().value("name").toString();
    }
    return texts.join(' ');
}

QString Store::normalize(const QString &text) {
    const QString decomposed = text.normalized(QString::NormalizationForm_D);
    QString out;
    out.reserve(decomposed.size());
    for (const QChar c : decomposed)
        if (c.category() != QChar::Mark_NonSpacing)
            out += c;
    return out.toCaseFolded();
}

bool Store::upsertMessage(const QJsonObject &incoming) {
    const QJsonObject message = withoutPluginPayloads(incoming);
    const QString guid = message.value("guid").toString();
    const QString chat = message.value("chat").toString();
    if (guid.isEmpty() || chat.isEmpty())
        return false;
    QSqlDatabase db = QSqlDatabase::database(m_name);
    QSqlQuery exists(db);
    exists.prepare("SELECT 1 FROM messages WHERE guid = ?");
    exists.addBindValue(guid);
    const bool isNew = !(exists.exec() && exists.next());

    QSqlQuery query(db);
    query.prepare("INSERT INTO messages (guid, chat, rowid_mac, sent, json, search) VALUES (?, ?, ?, ?, ?, ?) "
                  "ON CONFLICT(guid) DO UPDATE SET chat = excluded.chat, rowid_mac = excluded.rowid_mac, "
                  "sent = excluded.sent, json = excluded.json, search = excluded.search");
    query.addBindValue(guid);
    query.addBindValue(chat);
    query.addBindValue(message.value("rowid").toInteger());
    query.addBindValue(message.value("sent").toString());
    query.addBindValue(compact(message));
    query.addBindValue(normalize(messageText(message)));
    query.exec();
    emit messagesChanged(chat);
    return isNew;
}

int Store::dropMissing(const QString &chat, const QString &low, const QString &high, const QSet<QString> &keep) {
    if (high.isEmpty() || high < low)
        return 0;
    QSqlDatabase db = QSqlDatabase::database(m_name);
    QSqlQuery query(db);
    query.prepare("SELECT guid FROM messages WHERE chat = ? AND rowid_mac > 0 AND IFNULL(sent, '') BETWEEN ? AND ?");
    query.addBindValue(chat);
    query.addBindValue(low);
    query.addBindValue(high);
    QStringList gone;
    if (query.exec())
        while (query.next())
            if (!keep.contains(query.value(0).toString()))
                gone << query.value(0).toString();
    for (const QString &guid : gone) {
        QSqlQuery del(db);
        del.prepare("DELETE FROM messages WHERE guid = ?");
        del.addBindValue(guid);
        del.exec();
    }
    if (!gone.isEmpty())
        emit messagesChanged(chat);
    return int(gone.size());
}

QJsonObject Store::message(const QString &guid) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("SELECT json FROM messages WHERE guid = ?");
    query.addBindValue(guid);
    return query.exec() && query.next() ? parse(query.value(0).toByteArray()) : QJsonObject();
}

QList<QJsonObject> Store::messages(const QString &chat, int limit, qint64 beforeRowid) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    // Time order (then the Mac's ROWID), as banterd pages: ROWIDs aren't in time order.
    if (beforeRowid < 0) {
        query.prepare("SELECT json FROM messages WHERE chat = ? ORDER BY IFNULL(sent, '') DESC, rowid_mac DESC LIMIT ?");
        query.addBindValue(chat);
    } else {
        // Before that message: its sent time, or past every one when it's gone.
        query.prepare("SELECT json FROM messages, (SELECT IFNULL((SELECT IFNULL(sent, '') FROM messages WHERE chat = ? AND rowid_mac = ?), '~') AS s) b "
                      "WHERE chat = ? AND (IFNULL(sent, '') < b.s OR (IFNULL(sent, '') = b.s AND rowid_mac < ?)) "
                      "ORDER BY IFNULL(sent, '') DESC, rowid_mac DESC LIMIT ?");
        query.addBindValue(chat);
        query.addBindValue(beforeRowid);
        query.addBindValue(chat);
        query.addBindValue(beforeRowid);
    }
    query.addBindValue(limit);
    QList<QJsonObject> result;
    if (query.exec())
        while (query.next())
            result.prepend(parse(query.value(0).toByteArray()));
    return result;
}

int Store::messageCount(const QString &chat) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    if (chat.isEmpty()) {
        query.exec("SELECT COUNT(*) FROM messages");
    } else {
        query.prepare("SELECT COUNT(*) FROM messages WHERE chat = ?");
        query.addBindValue(chat);
        query.exec();
    }
    return query.next() ? query.value(0).toInt() : 0;
}

QList<QJsonObject> Store::search(const QString &text, const QString &chat, int limit) const {
    QList<QJsonObject> result;
    const QString needle = normalize(text.trimmed());
    if (needle.isEmpty())
        return result;
    QString pattern = needle;
    pattern.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare(chat.isEmpty()
                      ? "SELECT json FROM messages WHERE search LIKE ? ESCAPE '\\' ORDER BY sent DESC LIMIT ?"
                      : "SELECT json FROM messages WHERE chat = ? AND search LIKE ? ESCAPE '\\' ORDER BY sent DESC LIMIT ?");
    if (!chat.isEmpty())
        query.addBindValue(chat);
    query.addBindValue("%" + pattern + "%");
    query.addBindValue(limit);
    if (query.exec())
        while (query.next())
            result << parse(query.value(0).toByteArray());
    return result;
}

void Store::addOutbox(const OutboxItem &item) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("INSERT OR REPLACE INTO outbox (client_id, seq, chat, method, params, state, error, created) "
                  "VALUES (?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM outbox), ?, ?, ?, ?, ?, ?)");
    query.addBindValue(item.clientId);
    query.addBindValue(item.chat);
    query.addBindValue(item.method);
    query.addBindValue(compact(item.params));
    query.addBindValue(item.state);
    query.addBindValue(item.error);
    query.addBindValue((item.created.isValid() ? item.created : QDateTime::currentDateTimeUtc()).toString(Qt::ISODateWithMs));
    query.exec();
    emit outboxChanged();
}

void Store::updateOutbox(const QString &clientId, const QString &state, const QString &error) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("UPDATE outbox SET state = ?, error = ? WHERE client_id = ?");
    query.addBindValue(state);
    query.addBindValue(error);
    query.addBindValue(clientId);
    query.exec();
    emit outboxChanged();
}

void Store::setOutboxParams(const QString &clientId, const QJsonObject &params) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("UPDATE outbox SET params = ? WHERE client_id = ?");
    query.addBindValue(compact(params));
    query.addBindValue(clientId);
    query.exec();
    emit outboxChanged();
}

void Store::removeOutbox(const QString &clientId) {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("DELETE FROM outbox WHERE client_id = ?");
    query.addBindValue(clientId);
    query.exec();
    emit outboxChanged();
}

static OutboxItem readOutbox(const QSqlQuery &query) {
    OutboxItem item;
    item.clientId = query.value(0).toString();
    item.seq = query.value(1).toLongLong();
    item.chat = query.value(2).toString();
    item.method = query.value(3).toString();
    item.params = parse(query.value(4).toByteArray());
    item.state = query.value(5).toString();
    item.error = query.value(6).toString();
    item.created = QDateTime::fromString(query.value(7).toString(), Qt::ISODateWithMs);
    return item;
}

QList<OutboxItem> Store::outbox(const QString &chat) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    const QString columns = "SELECT client_id, seq, chat, method, params, state, error, created FROM outbox";
    if (chat.isEmpty()) {
        query.exec(columns + " ORDER BY seq");
    } else {
        query.prepare(columns + " WHERE chat = ? ORDER BY seq");
        query.addBindValue(chat);
        query.exec();
    }
    QList<OutboxItem> result;
    while (query.next())
        result << readOutbox(query);
    return result;
}

OutboxItem Store::outboxItem(const QString &clientId) const {
    QSqlQuery query(QSqlDatabase::database(m_name));
    query.prepare("SELECT client_id, seq, chat, method, params, state, error, created FROM outbox WHERE client_id = ?");
    query.addBindValue(clientId);
    return query.exec() && query.next() ? readOutbox(query) : OutboxItem();
}
