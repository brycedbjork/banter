// banter's tests. The backend ones run the real Backend against
// tests/fake/fake-banterd, a stand-in for `banterd serve` with made-up
// conversations, in temporary directories: no Mac, no real messages.

#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QProcess>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QtTest>

#include "backend.h"
#include "cache.h"
#include "connection.h"
#include "rowsmodel.h"
#include "store.h"
#include "theme.h"
#include "translator.h"

namespace {

const QString Fake = BANTER_SOURCE "/tests/fake/fake-banterd";
const QString Maya = "iMessage;-;maya.okafor@icloud.com";
const QString Tahoe = "iMessage;+;tahoe";
const QString Dad = "iMessage;-;dad";

void write(const QString &path, const QByteArray &contents) {
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(contents);
}

QJsonObject readJson(const QString &path) {
    QFile file(path);
    file.open(QIODevice::ReadOnly);
    return QJsonDocument::fromJson(file.readAll()).object();
}

// One fake Mac in a temporary directory: its state file, its control
// directory (requests.jsonl, inject/), and banter's data and cache beside it.
struct FakeMac {
    QTemporaryDir dir;

    QString state() const { return dir.path() + "/state.json"; }
    QStringList argv(const QStringList &extra = {}) const {
        return QStringList{"python3", Fake, "--state", state(), "--control", dir.path()} + extra;
    }
    Config config(const QStringList &extra = {}) const {
        Config config;
        config.command = argv(extra);
        config.dataDirectory = dir.path() + "/data";
        config.cacheDirectory = dir.path() + "/cache";
        return config;
    }
    // Runs a one-off fake command against the state while nothing serves it.
    bool run(const QStringList &args) const {
        QProcess process;
        process.start("python3", QStringList{Fake, "--state", state()} + args);
        return process.waitForFinished(10000) && process.exitCode() == 0;
    }
    void inject(const QJsonObject &command) const {
        QDir().mkpath(dir.path() + "/inject");
        static int n = 0;
        const QString path = dir.path() + QString("/inject/%1.json").arg(++n, 4, 10, QChar('0'));
        QFile file(path + ".tmp");
        file.open(QIODevice::WriteOnly);
        file.write(QJsonDocument(command).toJson());
        file.close();
        QFile::rename(path + ".tmp", path);
    }
    QList<QJsonObject> requests(const QString &method = {}) const {
        QList<QJsonObject> list;
        QFile file(dir.path() + "/requests.jsonl");
        if (!file.open(QIODevice::ReadOnly))
            return list;
        for (const QByteArray &line : file.readAll().split('\n')) {
            const QJsonObject object = QJsonDocument::fromJson(line).object();
            if (!object.isEmpty() && (method.isEmpty() || object.value("method").toString() == method))
                list << object;
        }
        return list;
    }
    int serverMessagesWithText(const QString &text) const {
        int count = 0;
        const QJsonObject messages = readJson(state()).value("messages").toObject();
        for (auto it = messages.begin(); it != messages.end(); ++it)
            if (Store::messageText(it.value().toObject()) == text)
                ++count;
        return count;
    }
};

int localMessagesWithText(Store *store, const QString &chat, const QString &text) {
    int count = 0;
    for (const QJsonObject &m : store->messages(chat, 1000))
        if (Store::messageText(m) == text)
            ++count;
    return count;
}

QVariantMap lastRow(RowsModel *model) {
    return model->count() ? model->rows().last() : QVariantMap();
}

bool waitLive(Backend &backend, int timeout = 15000) {
    QElapsedTimer timer;
    timer.start();
    while (backend.connectionState() != "live" || backend.store()->chats().isEmpty()) {
        if (timer.elapsed() > timeout)
            return false;
        QTest::qWait(20);
    }
    return true;
}

} // namespace

class BanterTests : public QObject {
    Q_OBJECT

private slots:
    // Connection ----------------------------------------------------------------

    void takesWholeLinesOnly() {
        QByteArray buffer = "{\"a\":1}\n{\"b\":";
        auto lines = Connection::takeLines(buffer);
        QCOMPARE(lines.size(), 1);
        QCOMPARE(lines.first(), QByteArray("{\"a\":1}"));
        QCOMPARE(buffer, QByteArray("{\"b\":"));
        // A long line, as an attachment chunk is, arriving in pieces.
        const QByteArray big(400 * 1024, 'x');
        buffer += "\"" + big;
        QVERIFY(Connection::takeLines(buffer).isEmpty());
        buffer += "\"}\r\n";
        lines = Connection::takeLines(buffer);
        QCOMPARE(lines.size(), 1);
        QCOMPARE(lines.first().size(), big.size() + 8);
        QVERIFY(buffer.isEmpty());
    }

    void backsOffOnTheProtocolsLadder() {
        QList<int> ladder;
        for (int attempt = 0; attempt < 9; ++attempt)
            ladder << Connection::backoffSeconds(attempt);
        QCOMPARE(ladder, (QList<int>{1, 2, 4, 8, 16, 30, 30, 30, 30}));
    }

    void reportsWhySshFailed() {
        FakeMac mac;
        Connection connection(mac.argv({"--fail", "ssh: connect to host workstation port 22: Operation timed out"}));
        connection.start();
        QTRY_COMPARE_WITH_TIMEOUT(connection.state(), Connection::Waiting, 10000);
        QCOMPARE(connection.lastError(), QString("ssh: connect to host workstation port 22: Operation timed out"));
        QVERIFY(connection.retryIn() >= 1);
        RpcError error;
        connection.request("chats.list", {}, [&](const QJsonValue &, const RpcError &e) { error = e; });
        QCOMPARE(error.kind, QString("disconnected"));
    }

    // Theme ---------------------------------------------------------------------

    void themeFallsBack() {
        QTemporaryDir dir;
        Theme theme(dir.path());
        QCOMPARE(theme.accent(), QColor("#FFD60A"));
        QVERIFY(theme.dark());
        QCOMPARE(theme.radius(), 0);
    }

    void themeReadsEveryColor() {
        QTemporaryDir dir;
        QDir(dir.path()).mkpath("theme");
        write(dir.path() + "/theme/colors.toml",
              "mode = \"light\"\naccent = \"#7a4f00\"\nselection = \"#f2dfa1\"\nmuted = \"#70695e\"\n"
              "background = \"#f4f3ef\"\ndark_background = \"#e8e6e0\"\ndarker_background = \"#d3d0c8\"\n"
              "lighter_background = \"#faf9f6\"\nforeground = \"#111110\"\nlight_foreground = \"#3f3d39\"\n"
              "green = \"#406335\"\nred = \"#9e352b\"\nblue = \"#365b82\"\nhyprland_inactive_border = \"rgb(d3d0c8)\"\n");
        Theme theme(dir.path());
        QVERIFY(!theme.dark());
        QCOMPARE(theme.bg(), QColor("#f4f3ef"));
        QCOMPARE(theme.side(), QColor("#e8e6e0"));
        QCOMPARE(theme.deep(), QColor("#d3d0c8"));
        QCOMPARE(theme.raised(), QColor("#faf9f6"));
        QCOMPARE(theme.fg2(), QColor("#3f3d39"));
        QCOMPARE(theme.green(), QColor("#406335"));
        // On a light theme received bubbles sit a step darker, lines two.
        QCOMPARE(theme.recv(), QColor("#e8e6e0"));
        QCOMPARE(theme.line(), QColor("#d3d0c8"));
        // A dark accent takes light ink.
        QCOMPARE(theme.onAccent(), QColor("#faf9f6"));
    }

    void themeDerivesWhatAnOlderThemeLacks() {
        QTemporaryDir dir;
        QDir(dir.path()).mkpath("theme");
        write(dir.path() + "/theme/colors.toml", "accent = \"#ffc81e\"\nbackground = \"#111110\"\nforeground = \"#f4f3ef\"\n");
        Theme theme(dir.path());
        QVERIFY(theme.dark());
        QCOMPARE(theme.accent(), QColor("#ffc81e"));
        QVERIFY(theme.side().isValid() && theme.raised().isValid() && theme.muted().isValid());
        QVERIFY(Theme::luminance(theme.raised()) > Theme::luminance(theme.bg()));
        QCOMPARE(theme.onAccent(), QColor("#111110"));
    }

    // A theme switch replaces the theme symlink; banter follows without a restart.
    void themeFollowsASwitch() {
        QTemporaryDir dir;
        QDir(dir.path()).mkpath("themes/light");
        QDir(dir.path()).mkpath("themes/dark");
        QDir(dir.path()).mkpath("current");
        write(dir.path() + "/themes/light/colors.toml", "mode = \"light\"\naccent = \"#7a4f00\"\nbackground = \"#f4f3ef\"\nforeground = \"#111110\"\n");
        write(dir.path() + "/themes/dark/colors.toml", "mode = \"dark\"\naccent = \"#ffc81e\"\nbackground = \"#111110\"\nforeground = \"#f4f3ef\"\n");
        QVERIFY(QFile::link(dir.path() + "/themes/light", dir.path() + "/current/theme"));
        Theme theme(dir.path() + "/current");
        QCOMPARE(theme.accent(), QColor("#7a4f00"));
        QSignalSpy changed(&theme, &Theme::changed);

        QFile::remove(dir.path() + "/current/theme");
        QVERIFY(QFile::link(dir.path() + "/themes/dark", dir.path() + "/current/theme"));
        QTRY_COMPARE(theme.accent(), QColor("#ffc81e"));
        QVERIFY(theme.dark());
        QVERIFY(changed.count() >= 1);

        // And again, so the watcher was re-armed after the first switch.
        QFile::remove(dir.path() + "/current/theme");
        QVERIFY(QFile::link(dir.path() + "/themes/light", dir.path() + "/current/theme"));
        QTRY_COMPARE(theme.accent(), QColor("#7a4f00"));
        QVERIFY(!theme.dark());
    }

    void themeFollowsHyprlandRounding() {
        QTemporaryDir dir;
        const QString response = dir.filePath("response.json"), command = dir.filePath("hyprctl");
        write(command, "#!/bin/sh\ncat '" + response.toUtf8() + "'\n");
        QVERIFY(QFile::setPermissions(command, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner));
        write(response, "{\"int\":0}");
        Theme theme(dir.path(), nullptr, command);
        QCOMPARE(theme.radius(), 0);
        write(response, "{\"int\":6}");
        QTRY_COMPARE(theme.radius(), 6);
    }

    // Translator ------------------------------------------------------------------

    void translatorFallsBackToEnglish() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.language(), QString("en"));
        QVERIFY(translator.translate("Main", "Send").isNull());
    }

    void translatorFollowsTheLanguageFile() {
        QTemporaryDir dir;
        write(dir.path() + "/language", "pt-BR\n");
        write(dir.path() + "/pt.json", R"({"Send": "Enviar", "Search": "Pesquisar"})");
        write(dir.path() + "/pt-BR.json", R"({"Search": "Buscar"})");
        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.translate("Main", "Search"), QString("Buscar"));
        QCOMPARE(translator.translate("Main", "Send"), QString("Enviar"));
        QVERIFY(translator.translate("Main", "Quit").isNull());
    }

    void translatorPicksPluralForms() {
        QTemporaryDir dir;
        write(dir.path() + "/language", "ru\n");
        write(dir.path() + "/en.json", R"({"%n chats": {"one": "%n chat", "other": "%n chats"}})");
        write(dir.path() + "/ru.json", R"({"%n chats": {"one": "%n чат", "few": "%n чата", "many": "%n чатов", "other": "%n чата"}})");
        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.translate("Main", "%n chats", nullptr, 21), QString("%n чат"));
        QCOMPARE(translator.translate("Main", "%n chats", nullptr, 25), QString("%n чатов"));
    }

    void englishCatalogLoads() {
        QTemporaryDir dir;
        write(dir.path() + "/language", "en\n");
        Translator translator(dir.path() + "/language", ":/i18n");
        QCOMPARE(translator.translate("Backend", "%n chats", nullptr, 1), QString("%n chat"));
    }

    // Store and cache ---------------------------------------------------------------

    void searchIgnoresCaseAndAccents() {
        QTemporaryDir dir;
        Store store(dir.path() + "/banter.db");
        QVERIFY(store.isOpen());
        store.upsertMessage({{"guid", "a"}, {"chat", "c"}, {"rowid", 1}, {"sent", "2026-12-01T10:00:00Z"},
                             {"parts", QJsonArray{QJsonObject{{"index", 0}, {"kind", "text"}, {"text", "Ça va? Café at 6"}}}}});
        store.upsertMessage({{"guid", "b"}, {"chat", "c"}, {"rowid", 2}, {"sent", "2026-12-01T11:00:00Z"},
                             {"parts", QJsonArray{QJsonObject{{"index", 0}, {"kind", "text"}, {"text", "100% sure"}}}}});
        QCOMPARE(store.search("CAFE").size(), 1);
        QCOMPARE(store.search("ca va").size(), 1);
        QCOMPARE(store.search("100%").size(), 1);
        QCOMPARE(store.search("%").size(), 1);
        QCOMPARE(store.search("_").size(), 0);
        // Upserting the same guid replaces, never duplicates.
        QVERIFY(!store.upsertMessage({{"guid", "a"}, {"chat", "c"}, {"rowid", 1}, {"sent", "2026-12-01T10:00:00Z"}}));
        QCOMPARE(store.messageCount("c"), 2);
    }

    void cacheKeepsOnlyVerifiedAttachments() {
        QTemporaryDir dir;
        Cache cache(dir.path(), 1024 * 1024);
        write(cache.partialPath("g1", "thumb"), "hello");
        const QString sha = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
        const QString path = cache.commitAttachment("g1", "thumb", "image/jpeg", sha);
        QVERIFY(path.endsWith(".jpg"));
        QCOMPARE(cache.attachment("g1", "thumb"), path);

        write(cache.partialPath("g2", "thumb"), "corrupt");
        QVERIFY(cache.commitAttachment("g2", "thumb", "image/jpeg", sha).isEmpty());
        QVERIFY(cache.attachment("g2", "thumb").isEmpty());
        QVERIFY(!QFile::exists(cache.partialPath("g2", "thumb")));
    }

    void cacheKeysPhotosByTheirHash() {
        QTemporaryDir dir;
        Cache cache(dir.path(), 1024 * 1024);
        const QString path = cache.storePhoto("ab12", "image/jpeg", "jpeg bytes");
        QVERIFY(path.endsWith("ab12.jpg"));
        QCOMPARE(cache.photo("ab12"), path);
        QVERIFY(cache.photo("cd34").isEmpty());
        QVERIFY(cache.storePhoto("../escape", "image/jpeg", "x").isEmpty());
        QVERIFY(cache.storePhoto("ab12", "image/jpeg", QByteArray()).isEmpty());
    }

    void cacheEvictsLeastRecentlyUsedOverItsCap() {
        QTemporaryDir dir;
        Cache cache(dir.path(), 25);
        for (const QString &name : {"one", "two", "three"}) {
            const QByteArray data(10, name.at(0).toLatin1());
            write(cache.partialPath(name, "original"), data);
            QVERIFY(!cache.commitAttachment(name, "original", "text/plain",
                                            QCryptographicHash::hash(data, QCryptographicHash::Sha256).toHex()).isEmpty()
                    || name == "three");
            // Distinct times, so the order is unambiguous.
            QFile file(dir.path() + "/attachments");
            for (const QString &f : QDir(dir.path() + "/attachments").entryList(QDir::Files)) {
                QFile entry(dir.path() + "/attachments/" + f);
                if (entry.open(QIODevice::ReadWrite) && f.contains(QCryptographicHash::hash(name.toUtf8(), QCryptographicHash::Sha1).toHex()))
                    entry.setFileTime(QDateTime::currentDateTime().addSecs(name == "one" ? -300 : name == "two" ? -200 : -100),
                                      QFileDevice::FileModificationTime);
            }
        }
        cache.enforceCap();
        QVERIFY(cache.totalSize() <= 25);
        QVERIFY(cache.attachment("one", "original").isEmpty());
        QVERIFY(!cache.attachment("three", "original").isEmpty());
    }

    // Backend against the fake banterd ------------------------------------------------

    void syncsChatsAndOpensFromTheMirror() {
        FakeMac mac;
        {
            Backend backend(mac.config());
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
            QTRY_VERIFY(backend.chatModel()->count() >= 10);
            QCOMPARE(backend.chatModel()->get(0).value("name").toString(), QString("Maya Okafor"));
            backend.openChat(Maya);
            QTRY_VERIFY_WITH_TIMEOUT(backend.store()->messageCount(Maya) >= 9, 10000);
            QTRY_VERIFY(backend.threadModel()->indexOf("day:" + backend.store()->messages(Maya, 50).first().value("guid").toString()) >= 0);
        }
        // Offline: a fresh start against an unreachable Mac still shows it all.
        Backend offline(mac.config({"--fail", "ssh: Could not resolve hostname workstation"}));
        offline.notifier()->setEnabled(false);
        QCOMPARE(offline.chatModel()->count(), 10);
        offline.openChat(Maya);
        QVERIFY(offline.threadModel()->count() >= 9);
        offline.start();
        QTRY_COMPARE_WITH_TIMEOUT(offline.connectionState(), QString("offline"), 10000);
        QCOMPARE(offline.lastError(), QString("ssh: Could not resolve hostname workstation"));
    }

    void reconnectsAndResumesFromItsCursor() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        const QString cursor = backend.store()->meta("cursor");
        QVERIFY(!cursor.isEmpty());

        // The pipe drops; a message arrives on the Mac meanwhile.
        backend.connection()->stop();
        QVERIFY(mac.run({"inject-incoming", Dad, "landed, call you tonight"}));
        backend.connection()->start();
        QTRY_COMPARE_WITH_TIMEOUT(localMessagesWithText(backend.store(), Dad, "landed, call you tonight"), 1, 15000);

        const auto subscribes = mac.requests("subscribe");
        QCOMPARE(subscribes.size(), 2);
        QVERIFY(subscribes.first().value("params").toObject().value("cursor").isNull());
        QCOMPARE(subscribes.last().value("params").toObject().value("cursor").toString(), cursor);
        QVERIFY(backend.store()->meta("cursor").toInt() > cursor.toInt());
    }

    void reconnectsOnItsOwnAfterTheServerExits() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        mac.inject({{"cmd", "exit"}});
        QTRY_COMPARE_WITH_TIMEOUT(backend.connectionState(), QString("offline"), 5000);
        QTRY_COMPARE_WITH_TIMEOUT(backend.connectionState(), QString("live"), 10000);
        QCOMPARE(mac.requests("hello").size(), 2);
    }

    void resyncsWhenTheCursorExpired() {
        FakeMac mac;
        {
            Backend backend(mac.config());
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
        }
        Backend backend(mac.config({"--cursor-expired"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QTRY_VERIFY_WITH_TIMEOUT(mac.requests("chats.list").size() >= 2, 10000);
        QTRY_COMPARE(backend.connectionState(), QString("live"));
        const auto subscribes = mac.requests("subscribe");
        QVERIFY(subscribes.last().value("params").toObject().value("cursor").isNull());
    }

    void forgetsTheMirrorForADifferentMac() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.store()->upsertMessage({{"guid", "stale"}, {"chat", Dad}, {"rowid", 1}, {"sent", "2020-01-01T00:00:00Z"}});
        backend.connection()->stop();
        QJsonObject state = readJson(mac.state());
        state["db_id"] = "rebuilt-db";
        write(mac.state(), QJsonDocument(state).toJson());
        backend.connection()->start();
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->meta("db_id"), QString("rebuilt-db"), 10000);
        QTRY_VERIFY(backend.store()->message("stale").isEmpty());
        QTRY_VERIFY(backend.chatModel()->count() >= 10);
    }

    // The write lands on the Mac but the answer is lost with the connection;
    // banter retries with the same client_id and banterd answers the repeat
    // with its first result, so the message exists once.
    void dedupesARetriedSendByClientId() {
        FakeMac mac;
        Backend backend(mac.config({"--drop-before-reply", "send.text"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Dad);
        QCOMPARE(backend.sendText("on my way"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 15000);

        const auto sends = mac.requests("send.text");
        QCOMPARE(sends.size(), 2);
        QCOMPARE(sends.at(0).value("params").toObject().value("client_id"),
                 sends.at(1).value("params").toObject().value("client_id"));
        QCOMPARE(mac.serverMessagesWithText("on my way"), 1);
        QCOMPARE(localMessagesWithText(backend.store(), Dad, "on my way"), 1);
        auto shown = [&] {
            int count = 0;
            for (const QVariantMap &row : backend.threadModel()->rows())
                if (row.value("text").toString() == "on my way")
                    ++count;
            return count;
        };
        // The thread is rebuilt a beat after the store changes.
        QTRY_COMPARE(shown(), 1);
        QTest::qWait(100);
        QCOMPARE(shown(), 1);
    }

    void queuesSendsWhileOfflineAndSendsThemOnce() {
        FakeMac mac;
        {
            Backend backend(mac.config());
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
        }
        QString clientId;
        {
            Backend backend(mac.config({"--fail", "ssh: connect to host workstation port 22: Operation timed out"}));
            backend.notifier()->setEnabled(false);
            backend.start();
            QTRY_COMPARE_WITH_TIMEOUT(backend.connectionState(), QString("offline"), 10000);
            backend.openChat(Dad);
            QCOMPARE(backend.sendText("made it home"), QString());
            QCOMPARE(backend.queuedCount(), 1);
            const auto outbox = backend.store()->outbox();
            QCOMPARE(outbox.size(), 1);
            QCOMPARE(outbox.first().state, QString("queued"));
            clientId = outbox.first().clientId;
            QTRY_COMPARE(lastRow(backend.threadModel()).value("state").toString(), QString("queued"));
        }
        // Quit and come back: the queue is still there and goes out.
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        QCOMPARE(backend.store()->outbox().size(), 1);
        backend.start();
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 15000);
        QCOMPARE(mac.serverMessagesWithText("made it home"), 1);
        QCOMPARE(mac.requests("send.text").first().value("params").toObject().value("client_id").toString(), clientId);
        QTRY_COMPARE(localMessagesWithText(backend.store(), Dad, "made it home"), 1);
    }

    void cancelsAQueuedSend() {
        FakeMac mac;
        Backend backend(mac.config({"--fail", "ssh: no route to host"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        backend.openChat(Dad);
        backend.sendText("never mind");
        const QString clientId = backend.store()->outbox().first().clientId;
        backend.cancelOutbox(clientId);
        QCOMPARE(backend.store()->outbox().size(), 0);
    }

    void holdsActionsWhileLockedThenSendsThem() {
        FakeMac mac;
        Backend backend(mac.config({"--caps", R"({"react":"locked","chat.markRead":"locked"})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        QVERIFY(backend.locked());
        backend.openChat(Dad);
        QTRY_VERIFY(backend.store()->messageCount(Dad) > 0);
        const QString guid = backend.store()->messages(Dad, 1).first().value("guid").toString();
        QCOMPARE(backend.react(guid, 0, "like"), QString());
        QTRY_COMPARE(backend.heldCount(), 1);
        QCOMPARE(mac.requests("react").size(), 0);
        QTRY_VERIFY(lastRow(backend.threadModel()).value("held").toString().contains("held"));
        // Plain sends still go while locked; banterd reports them unknown
        // and tries anyway.
        mac.inject({{"cmd", "capabilities"}, {"capabilities", QJsonObject{{"send.text", "unknown"}}}});
        QTRY_COMPARE(backend.capability("send.text"), QString("unknown"));
        backend.sendText("leaving now");
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("leaving now"), 1, 10000);

        mac.inject({{"cmd", "capabilities"}, {"capabilities", QJsonObject{{"react", "ok"}, {"chat.markRead", "ok"}, {"send.text", "ok"}}}});
        QTRY_COMPARE_WITH_TIMEOUT(backend.heldCount(), 0, 10000);
        QTRY_VERIFY(!backend.locked());
        QTRY_COMPARE(backend.store()->message(guid).value("reactions").toArray().size(), 1);
    }

    void explainsWhatIsntBuilt() {
        FakeMac mac;
        Backend backend(mac.config({"--caps", R"({"react":"not_built","edit":"not_built","unsend":"not_built","reply":"not_built","chat.markRead":"not_built"})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        QTRY_VERIFY(backend.store()->messageCount(Maya) > 0);
        const QString guid = backend.store()->messages(Maya, 1).first().value("guid").toString();
        QVERIFY(!backend.react(guid, 0, "love").isEmpty());
        QVERIFY(!backend.sendReply(guid, 0, "sure").isEmpty());
        QVERIFY(!backend.markRead(Maya).isEmpty());
        QCOMPARE(backend.store()->outbox().size(), 0);
        const QVariantMap actions = backend.messageActions(guid);
        QCOMPARE(actions.value("react").toString(), QString("not_built"));
        QVERIFY(!actions.value("reactNote").toString().isEmpty());
        QVERIFY(!actions.value("canEdit").toBool());
    }

    void editAndUnsendFollowMessagesWindows() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Priya());
        QTRY_VERIFY(backend.store()->messageCount(Priya()) > 0);
        // Priya's thread holds one message of ours from hours ago.
        const QString old = backend.store()->messages(Priya(), 1).first().value("guid").toString();
        QVERIFY(!backend.messageActions(old).value("canEdit").toBool());
        QVERIFY(!backend.edit(old, 0, "new text").isEmpty());
        QVERIFY(!backend.unsend(old, 0).isEmpty());

        backend.sendText("dinner at 8?");
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 10000);
        const QString fresh = backend.lastEditable();
        QVERIFY(!fresh.isEmpty());
        QVERIFY(backend.messageActions(fresh).value("canUnsend").toBool());
        QCOMPARE(backend.edit(fresh, 0, "dinner at 8:30?"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(Store::messageText(backend.store()->message(fresh)), QString("dinner at 8:30?"), 10000);
        QTRY_VERIFY(lastRow(backend.threadModel()).value("edited").toBool());
    }

    void downloadsAndChecksAttachments() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        QTRY_VERIFY_WITH_TIMEOUT(!backend.cache()->attachment("att-cabin", "thumb").isEmpty(), 10000);
        QTRY_VERIFY(!backend.chatModel()->get(0).value("photo1").toString().isEmpty());

        FakeMac corrupt;
        Backend other(corrupt.config({"--corrupt-attachments"}));
        other.notifier()->setEnabled(false);
        other.start();
        QVERIFY(waitLive(other));
        other.openChat(Maya);
        QTRY_VERIFY_WITH_TIMEOUT(corrupt.requests("attachment.get").size() > 0, 10000);
        QTest::qWait(800);
        QVERIFY(other.cache()->attachment("att-cabin", "thumb").isEmpty());
    }

    void sendsAFileInChunks() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Dad);
        const QString path = mac.dir.path() + "/photo.png";
        write(path, QByteArray(500 * 1024, 'p'));
        QCOMPARE(backend.sendFile(path), QString());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 15000);
        QCOMPARE(mac.requests("send.file.chunk").size(), 3);
        QTRY_VERIFY(Store::messageText(backend.store()->messages(Dad, 1).value(0)) == "photo.png");
    }

    void notifiesForIncomingWithTheActionsTheMacCanDo() {
        FakeMac mac;
        Backend backend(mac.config({"--caps", R"({"react":"not_built"})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        QSignalSpy arrived(&backend, &Backend::messageArrived);
        mac.inject({{"cmd", "incoming"}, {"chat", Tahoe}, {"text", "who has the speaker"}, {"sender", "jonah"}});
        QTRY_COMPARE_WITH_TIMEOUT(arrived.count(), 1, 10000);
        const Notifier::Note note = backend.notifier()->last();
        QCOMPARE(note.chat, Tahoe);
        QCOMPARE(note.summary, QString("Jonah Reyes · Tahoe crew"));
        QCOMPARE(note.body, QString("who has the speaker"));
        QVERIFY(note.actions.contains("reply"));
        QVERIFY(!note.actions.contains("like"));
        QVERIFY(note.actions.contains("read"));
        QTRY_COMPARE(backend.chatModel()->get(backend.chatModel()->indexOf(Tahoe)).value("unread").toInt(), 4);
    }

    void searchFindsPeopleAndMessages() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.search("SAUL", false);
        QCOMPARE(backend.peopleResults().size(), 1);
        backend.search("sauna", false);
        // banterd's search fills in what the mirror hasn't seen yet.
        QTRY_VERIFY_WITH_TIMEOUT(backend.messageResults().size() >= 5, 10000);
        QVERIFY(backend.messageResults().first().toMap().value("html").toString().contains("<b>sauna</b>"));
        const QVariantMap hit = backend.messageResults().first().toMap();
        QVERIFY(backend.jumpTo(hit.value("chat").toString(), hit.value("guid").toString()) >= 0);
    }

private:
    static QString Priya() { return "iMessage;-;priya"; }
};

QTEST_MAIN(BanterTests)
#include "banter_tests.moc"
