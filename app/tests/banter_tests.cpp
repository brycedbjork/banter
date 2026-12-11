// banter's tests. The backend ones run the real Backend against
// tests/fake/fake-banterd, a stand-in for `banterd serve` with made-up
// conversations, in temporary directories: no Mac, no real messages.

#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickItem>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QClipboard>
#include <QGuiApplication>
#include <QRegularExpression>
#include <QProcess>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QtTest>

#include "appcontroller.h"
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
const QString Climb = "iMessage;+;climb";

// Types text as key presses, one character at a time.
void typeInto(QWindow *window, const char *text) {
    for (const char *c = text; *c; ++c)
        QTest::keyClick(window, *c);
}

bool write(const QString &path, const QByteArray &contents) {
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(contents) == contents.size();
}

QJsonObject readJson(const QString &path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? QJsonDocument::fromJson(file.readAll()).object() : QJsonObject();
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
        QVERIFY(write(path + ".tmp", QJsonDocument(command).toJson()));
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

int rowWithText(Backend &backend, const QString &text) {
    const auto &rows = backend.threadModel()->rows();
    for (int i = 0; i < rows.size(); ++i)
        if (rows.at(i).value("text").toString() == text)
            return i;
    return -1;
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

int lines(const QString &path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? file.readAll().count('\n') : 0;
}

// The window's item with this objectName. What a Repeater, ListView or Loader
// makes isn't a QObject child of the window, so findChild never finds it; walk
// the items instead. Popups aren't items: find those with findChild.
QQuickItem *item(QQuickItem *from, const QString &name) {
    for (auto *child : from->childItems()) {
        if (child->objectName() == name)
            return child;
        if (auto *found = item(child, name))
            return found;
    }
    return nullptr;
}

// A hyprctl that answers with response.json beside it and counts its calls.
QString fakeHyprctl(const QString &directory) {
    const QString command = directory + "/hyprctl";
    write(command, "#!/bin/bash\necho >> '" + directory.toUtf8() + "/calls'\ncat '" + directory.toUtf8()
                       + "/response.json'\n");
    QFile::setPermissions(command, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
    return command;
}

QJsonObject readCatalog(const QString &path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? QJsonDocument::fromJson(file.readAll()).object() : QJsonObject();
}

// The placeholders in a text, sorted: %1 to %99, and the count (%n, %Ln).
QStringList placeholders(const QString &text) {
    static const QRegularExpression placeholder("%L?(?:[1-9][0-9]?|n)");
    QStringList found;
    for (auto it = placeholder.globalMatch(text); it.hasNext();)
        found << it.next().captured();
    found.sort();
    return found;
}

// Every text the sources hand to qsTr() or tr(), and whether a call passes it
// a count. It walks the code a token at a time, so a string never hides a
// comment or the other way round, C++'s adjacent literals join, and QML's
// single quotes count. A text that isn't a literal can't be in a catalog.
QMap<QString, bool> translatables(const QString &folder, QStringList *problems) {
    QMap<QString, bool> found;
    for (const QFileInfo &info : QDir(folder).entryInfoList({"*.qml", "*.js", "*.cpp", "*.h"}, QDir::Files)) {
        QFile file(info.filePath());
        if (!file.open(QIODevice::ReadOnly))
            continue;
        const QString code = QString::fromUtf8(file.readAll());
        qsizetype i = 0;
        auto literal = [&](QString *text) {
            const QChar quote = code[i++];
            for (; i < code.size() && code[i] != quote; ++i) {
                if (code[i] == '\\' && i + 1 < code.size()) {
                    const QChar escaped = code[++i];
                    const int digits = escaped == 'u' ? 4 : escaped == 'x' ? 2 : 0;
                    bool hex = false;
                    const ushort unit = code.mid(i + 1, digits).toUShort(&hex, 16);
                    if (digits && hex) {
                        *text += QChar(unit);
                        i += digits;
                    } else {
                        *text += escaped == 'n' ? QChar('\n') : escaped == 't' ? QChar('\t') : escaped;
                    }
                } else {
                    *text += code[i];
                }
            }
            ++i;
        };
        auto skipSpace = [&] {
            while (i < code.size() && code[i].isSpace())
                ++i;
        };
        while (i < code.size()) {
            const QChar c = code[i];
            if (code.mid(i, 2) == "//") {
                i = code.indexOf('\n', i);
                if (i < 0)
                    break;
            } else if (code.mid(i, 2) == "/*") {
                i = code.indexOf("*/", i + 2);
                if (i < 0)
                    break;
                i += 2;
            } else if (c == '"' || c == '\'') {
                QString skipped;
                literal(&skipped);
            } else if (c.isLetter() || c == '_') {
                const qsizetype start = i;
                while (i < code.size() && (code[i].isLetterOrNumber() || code[i] == '_'))
                    ++i;
                const QString word = code.mid(start, i - start);
                skipSpace();
                if ((word != "qsTr" && word != "tr") || i >= code.size() || code[i] != '(')
                    continue;
                ++i;
                skipSpace();
                if (i >= code.size() || (code[i] != '"' && code[i] != '\'')) {
                    *problems << info.fileName() + ": not a literal: " + code.mid(start, 40);
                    continue;
                }
                QString text;
                do {
                    literal(&text);
                    skipSpace();
                } while (i < code.size() && code[i] == '"');
                // The arguments after the text, to the call's closing parenthesis.
                int depth = 0, commas = 0;
                while (i < code.size()) {
                    const QChar d = code[i];
                    if (d == '"' || d == '\'') {
                        QString skipped;
                        literal(&skipped);
                        continue;
                    }
                    if (d == '(' || d == '[' || d == '{')
                        ++depth;
                    else if ((d == ')' || d == ']' || d == '}') && depth-- == 0)
                        break;
                    else if (d == ',' && depth == 0)
                        ++commas;
                    ++i;
                }
                found[text] = found.value(text) || commas >= 2;
            } else {
                ++i;
            }
        }
    }
    return found;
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
        QVERIFY(!theme.light());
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
        QVERIFY(theme.light());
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
        QVERIFY(!theme.light());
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
        QVERIFY(!theme.light());
        QVERIFY(changed.count() >= 1);

        // And again, so the watcher was re-armed after the first switch.
        QFile::remove(dir.path() + "/current/theme");
        QVERIFY(QFile::link(dir.path() + "/themes/light", dir.path() + "/current/theme"));
        QTRY_COMPARE(theme.accent(), QColor("#7a4f00"));
        QVERIFY(theme.light());
    }

    void themeAsksHyprlandAgainOnlyWhenItReloads() {
        // The fake Hyprland lives outside the theme directory, whose changes
        // the Theme also follows.
        QTemporaryDir dir, hypr;
        const QString command = fakeHyprctl(hypr.path());
        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":4}"));
        QLocalServer events;
        QVERIFY(events.listen(hypr.filePath("events.sock")));

        // Once on start, and once more when the event socket connects.
        Theme theme(dir.path(), nullptr, command, events.fullServerName());
        QTRY_VERIFY(events.hasPendingConnections());
        QLocalSocket *hyprland = events.nextPendingConnection();
        QTRY_COMPARE(lines(hypr.filePath("calls")), 2);
        QTRY_COMPARE(theme.radius(), 4);

        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":10}"));
        QTest::qWait(300);
        QCOMPARE(lines(hypr.filePath("calls")), 2);
        // Events arrive in pieces; only a whole configreloaded line counts.
        hyprland->write("activewindow>>kitty,~\nconfigrel");
        hyprland->flush();
        QTest::qWait(100);
        QCOMPARE(lines(hypr.filePath("calls")), 2);
        hyprland->write("oaded>>\n");
        QTRY_COMPARE(theme.radius(), 10);
        QCOMPARE(lines(hypr.filePath("calls")), 3);
    }

    void themeReachesHyprlandOnceItListens() {
        QTemporaryDir dir, hypr;
        const QString command = fakeHyprctl(hypr.path());
        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":4}"));
        Theme theme(dir.path(), nullptr, command, hypr.filePath("events.sock"));
        QTRY_COMPARE(theme.radius(), 4);

        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":8}"));
        QLocalServer events;
        QVERIFY(events.listen(hypr.filePath("events.sock")));
        QTRY_VERIFY_WITH_TIMEOUT(events.hasPendingConnections(), 5000);
        QTRY_COMPARE(theme.radius(), 8);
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

    void englishCatalogListsEveryString() {
        // en.json is what translators work from: every text the sources
        // translate is in it, as itself or, when counted, as its English
        // plural forms, and nothing else is.
        const QString sources = QFileInfo(QFINDTESTDATA("../src/Main.qml")).absolutePath();
        QStringList problems;
        const QMap<QString, bool> used = translatables(sources, &problems);
        const QJsonObject english = readCatalog(sources + "/i18n/en.json");
        for (auto it = used.begin(); it != used.end(); ++it) {
            const QJsonValue value = english.value(it.key());
            if (value.isUndefined())
                problems << "missing from en.json: " + it.key();
            else if (it.value() && (value.toObject().keys() != QStringList{"one", "other"}
                                    || value.toObject().value("other").toString() != it.key()))
                problems << "counted, so needs its one and other forms: " + it.key();
            else if (!it.value() && value.toString() != it.key())
                problems << "should be itself: " + it.key();
        }
        for (const QString &key : english.keys())
            if (!used.contains(key))
                problems << "in en.json but no source translates it: " + key;
        QVERIFY2(problems.isEmpty(), qPrintable(problems.join('\n')));
    }

    void catalogsMatchTheEnglishOne() {
        // A catalog may lack a string (it shows in English meanwhile), but what
        // it has translates something in en.json, with the same placeholders,
        // and a counted string has every form its language uses.
        const QString folder = QFileInfo(QFINDTESTDATA("../src/i18n/en.json")).absolutePath();
        const QJsonObject english = readCatalog(folder + "/en.json");
        QStringList problems;
        for (const QFileInfo &file : QDir(folder).entryInfoList({"*.json"}, QDir::Files)) {
            const QString code = file.completeBaseName();
            const QJsonObject catalog = readCatalog(file.filePath());
            if (catalog.isEmpty())
                problems << code + ": not a JSON object, or empty";
            // Some languages reach a form only at a million ("many" in French).
            QSet<QString> categories{"other", Translator::pluralCategory(code, 1000000)};
            for (long long n = 0; n <= 1000; ++n)
                categories << Translator::pluralCategory(code, n);
            for (auto it = catalog.begin(); it != catalog.end(); ++it) {
                const QString where = code + ": " + it.key() + ": ";
                const QJsonValue source = english.value(it.key());
                if (source.isUndefined()) {
                    problems << where + "not in en.json";
                } else if (source.isString()) {
                    if (!it.value().isString() || it.value().toString().isEmpty())
                        problems << where + "needs a translation";
                    else if (placeholders(it.value().toString()) != placeholders(it.key()))
                        problems << where + "has other placeholders than the English";
                } else {
                    const QJsonObject forms = it.value().toObject();
                    const QStringList wanted = placeholders(source.toObject().value("other").toString());
                    for (const QString &category : categories)
                        if (forms.value(category).toString().isEmpty())
                            problems << where + "needs its " + category + " form";
                    // A form other than "other" may say its number in words.
                    for (auto form = forms.begin(); form != forms.end(); ++form) {
                        const QStringList has = placeholders(form.value().toString());
                        QStringList needed = wanted;
                        if (form.key() != "other")
                            needed.removeIf([&](const QString &p) { return p.endsWith('n') && !has.contains(p); });
                        if (has != needed)
                            problems << where + form.key() + " has other placeholders than the English";
                    }
                }
            }
        }
        QVERIFY2(problems.isEmpty(), qPrintable(problems.join('\n')));
    }

    // The real window, with the real Theme, Translator and Backend, on a first
    // run: it loads without a QML warning, asks before it connects, and
    // connects (to the fake banterd) only once ↵ says so.
    void firstRunAsksBeforeConnecting() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        AppController controller(false);
        QVERIFY(backend.askToConnect());

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));

        QCOMPARE(backend.checks().first().toMap().value("title").toString(), QString("Connect to workstation over SSH"));
        // Space doesn't skip past the question, and nothing has run.
        QTest::keyClick(window, Qt::Key_Space);
        QTest::qWait(200);
        QVERIFY(backend.askToConnect());
        QVERIFY(!backend.setupDone());
        QCOMPARE(backend.connection()->state(), Connection::Stopped);
        QVERIFY(!QFile::exists(mac.dir.path() + "/requests.jsonl"));

        QTest::keyClick(window, Qt::Key_Return);
        QVERIFY(!backend.askToConnect());
        QVERIFY(waitLive(backend));
        QTRY_COMPARE(backend.checks().first().toMap().value("state").toString(), QString("done"));

        // A later run remembers the answer.
        QCOMPARE(backend.store()->meta("connect_approved"), QString("1"));
        QCoreApplication::removeTranslator(&translator);
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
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

    void dropMissingKeepsWhatThePageSent() {
        QTemporaryDir dir;
        Store store(dir.path() + "/banter.db");
        const auto at = [](int i) { return QString("2026-12-01T10:00:0%1.000Z").arg(i); };
        for (int i = 1; i <= 5; ++i)
            store.upsertMessage({{"guid", QString("m%1").arg(i)}, {"chat", "c"}, {"rowid", 10 - i}, {"sent", at(i)}});
        store.upsertMessage({{"guid", "other"}, {"chat", "d"}, {"rowid", 3}, {"sent", at(3)}});
        store.upsertMessage({{"guid", "pending"}, {"chat", "c"}, {"rowid", 0}, {"sent", at(3)}});
        // A page that covered 2..4 in time and left out 3 (a tapback an older banterd mirrored).
        QCOMPARE(store.dropMissing("c", at(2), at(4), {"m2", "m4"}), 1);
        QVERIFY(store.message("m3").isEmpty());
        QVERIFY(!store.message("m1").isEmpty());
        QVERIFY(!store.message("m5").isEmpty());
        QVERIFY(!store.message("other").isEmpty());
        QVERIFY(!store.message("pending").isEmpty()); // not on the Mac yet
        QCOMPARE(store.dropMissing("c", QString(), QString(), {}), 0); // never without a real range
        // Time order, whatever the ROWIDs say.
        const QList<QJsonObject> page = store.messages("c", 2);
        QCOMPARE(page.last().value("guid").toString(), QString("m5"));
    }

    void dropsLinkPreviewPayloads() {
        // A link arrives with Messages' own preview files beside its text;
        // banter keeps the link and drops the files, in the thread and the list.
        QTemporaryDir dir;
        Store store(dir.path() + "/banter.db");
        const QJsonObject payload{{"guid", "p1"}, {"name", "6FD4E80C.pluginPayloadAttachment"}, {"mime", "application/octet-stream"}};
        const QJsonObject photo{{"guid", "p2"}, {"name", "IMG_1.HEIC"}, {"mime", "image/heic"}};
        const QJsonObject message{{"guid", "l"}, {"chat", "c"}, {"rowid", 1}, {"sent", "2026-12-01T10:00:00Z"},
                                  {"parts", QJsonArray{QJsonObject{{"index", 0}, {"kind", "text"}, {"text", "https://example.com/"}},
                                                       QJsonObject{{"index", 1}, {"kind", "attachment"}, {"attachment", payload}},
                                                       QJsonObject{{"index", 2}, {"kind", "attachment"}, {"attachment", photo}}}}};
        store.upsertMessage(message);
        const QJsonArray parts = store.message("l").value("parts").toArray();
        QCOMPARE(parts.size(), 2);
        QCOMPARE(parts.at(1).toObject().value("attachment").toObject().value("name").toString(), QString("IMG_1.HEIC"));
        store.upsertChat({{"chat", "c"}, {"last_message", message}});
        QCOMPARE(store.chat("c").value("last_message").toObject().value("parts").toArray().size(), 2);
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
        for (const QString name : {"one", "two", "three"}) {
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
        QCOMPARE(offline.chatModel()->count(), 12); // 10 Messages chats and 2 WhatsApp ones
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
            QTRY_COMPARE(lastRow(backend.threadModel()).value("sendState").toString(), QString("queued"));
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

    void aWriteBanterdCantDoFailsOnceInsteadOfLooping() {
        FakeMac mac;
        Backend backend(mac.config({"--no-whatsapp-groups"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        // banterd can't send to a WhatsApp group yet, though whatsapp.send.text is ok.
        const QString group = "whatsapp:120363000000000001@g.us";
        backend.openChat(group);
        QCOMPARE(backend.sendText("does the 14th work?"), QString());
        QTRY_VERIFY_WITH_TIMEOUT([&] {
            const auto items = backend.store()->outbox(group);
            return items.size() == 1 && items.first().state == "failed";
        }(), 10000);
        QVERIFY(backend.store()->outbox(group).first().error.contains("groups"));
        // Asked once, not over and over; and a later send isn't stuck behind it.
        QTest::qWait(1500);
        QCOMPARE(mac.requests("send.text").size(), 1);
        backend.openChat(Dad);
        backend.sendText("on my way");
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("on my way"), 1, 10000);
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

    void showsWhatsAppChatsBesideMessages() {
        const QString lisbon = "whatsapp:120363000000000001@g.us", tomas = "whatsapp:14155550166@s.whatsapp.net";
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        // One list, newest first, each row saying its network.
        QTRY_VERIFY(backend.chatModel()->indexOf(lisbon) >= 0);
        QCOMPARE(backend.chatModel()->get(backend.chatModel()->indexOf(lisbon)).value("service").toString(), QString("WhatsApp"));
        QCOMPARE(backend.chatModel()->get(backend.chatModel()->indexOf(Maya)).value("service").toString(), QString("iMessage"));
        QVERIFY(!backend.chatModel()->get(backend.chatModel()->indexOf(lisbon)).value("sms").toBool());

        // Text goes out on WhatsApp, as whatsapp.send.text allows.
        backend.openChat(lisbon);
        QTRY_VERIFY(backend.store()->messageCount(lisbon) >= 3);
        QVERIFY(backend.currentChatInfo().value("subtitle").toString().startsWith("WhatsApp"));
        QCOMPARE(backend.sendText("see you at the airport"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("see you at the airport"), 1, 10000);
        // So do files, as whatsapp.send.file allows.
        const QString photo = mac.dir.path() + "/harbour.png";
        write(photo, QByteArray(40 * 1024, 'p'));
        QCOMPARE(backend.sendFile(photo), QString());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 15000);
        QCOMPARE(mac.requests("send.file").last().value("params").toObject().value("chat").toString(), lisbon);
        QTRY_VERIFY(Store::messageText(backend.store()->messages(lisbon, 1).value(0)) == "harbour.png");

        // A tapback key sends WhatsApp's nearest emoji, and the key lights up for it.
        const QString guid = backend.store()->messages(lisbon, 50).last().value("guid").toString();
        QVERIFY(guid.startsWith("whatsapp:"));
        QVariantMap actions = backend.messageActions(guid);
        QVERIFY(actions.value("reactAvailable").toBool());
        QVERIFY(actions.value("replyAvailable").toBool());
        QCOMPARE(actions.value("glyphs").toStringList(), QStringList({"❤️", "👍", "👎", "😂", "😮", "🙏"}));
        QVERIFY(!actions.value("showEdit").toBool());
        QVERIFY(!actions.value("showUnsend").toBool());
        QCOMPARE(backend.react(guid, 0, "love"), QString());
        QTRY_COMPARE(mac.requests("react").size(), 1);
        QCOMPARE(mac.requests("react").last().value("params").toObject().value("kind").toString(), QString("emoji"));
        QCOMPARE(mac.requests("react").last().value("params").toObject().value("emoji").toString(), QString("❤️"));
        QVERIFY(!mac.requests("react").last().value("params").toObject().value("remove").toBool());
        QTRY_COMPARE(backend.messageActions(guid).value("myReaction").toString(), QString("love"));
        // The same key again takes it back.
        QCOMPARE(backend.react(guid, 0, "love"), QString());
        QTRY_COMPARE(mac.requests("react").size(), 2);
        QVERIFY(mac.requests("react").last().value("params").toObject().value("remove").toBool());
        QTRY_COMPARE(backend.messageActions(guid).value("myReaction").toString(), QString());
        // Opening a WhatsApp chat with unread messages marks it read on the Mac.
        backend.setWindowActive(true);
        backend.openChat(tomas);
        QTRY_VERIFY(backend.store()->messageCount(tomas) >= 2);
        const auto markedTomas = [&mac, &tomas] {
            for (const QJsonObject &r : mac.requests("chat.markRead"))
                if (r.value("params").toObject().value("chat").toString() == tomas)
                    return true;
            return false;
        };
        QTRY_VERIFY(markedTomas());
        QTRY_COMPARE(backend.chatModel()->get(backend.chatModel()->indexOf(tomas)).value("unread").toInt(), 0);

        // WhatsApp closed on the Mac: its sends wait; Messages' still go.
        mac.inject({{"cmd", "capabilities"}, {"capabilities", QJsonObject{{"whatsapp.send.text", "whatsapp_down"}}}});
        QTRY_COMPARE(backend.capability("whatsapp.send.text"), QString("whatsapp_down"));
        backend.openChat(tomas);
        QCOMPARE(backend.sendText("ferry at 9"), QString());
        QTRY_COMPARE(backend.heldCount(), 1);
        QCOMPARE(mac.serverMessagesWithText("ferry at 9"), 0);
        backend.openChat(Maya);
        backend.sendText("on my way");
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("on my way"), 1, 10000);
        mac.inject({{"cmd", "capabilities"}, {"capabilities", QJsonObject{{"whatsapp.send.text", "ok"}}}});
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("ferry at 9"), 1, 10000);
    }

    void retriesAFailedMarkReadQuietly() {
        // Messages couldn't mark it read: banter tries again while the chat is
        // open, never as a "Not sent" or a notice, and the badge clears once
        // it works.
        FakeMac mac;
        Backend backend(mac.config({"--fail-writes", R"({"chat.markRead":2})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.setWindowActive(true);
        QTRY_VERIFY(backend.chatModel()->get(backend.chatModel()->indexOf(Tahoe)).value("unread").toInt() > 0);
        backend.openChat(Tahoe);
        QTRY_COMPARE_WITH_TIMEOUT(mac.requests("chat.markRead").size(), 1, 10000);
        QTRY_COMPARE(backend.store()->outbox().size(), 0);
        QCOMPARE(backend.queuedCount(), 0);
        QVERIFY(backend.notice().isEmpty());
        for (const QVariantMap &row : backend.threadModel()->rows())
            QVERIFY(row.value("type").toString() != "pending");
        QTRY_COMPARE_WITH_TIMEOUT(backend.chatModel()->get(backend.chatModel()->indexOf(Tahoe)).value("unread").toInt(), 0, 15000);
        QCOMPARE(mac.requests("chat.markRead").size(), 3);
        QVERIFY(backend.notice().isEmpty());
        // The fake sends chat.changed before its answer: the outbox empties a moment later.
        QTRY_COMPARE(backend.store()->outbox().size(), 0);
    }

    void givesUpOnMarkReadUntilTheChatIsOpenedAgain() {
        FakeMac mac;
        const Config config = mac.config({"--fail-writes", R"({"chat.markRead":99})"});
        {
            // A failed one an earlier banter kept is dropped at start.
            Backend old(config);
            OutboxItem stale;
            stale.clientId = "stale-mark-read";
            stale.chat = Tahoe;
            stale.method = "chat.markRead";
            stale.params = {{"chat", Tahoe}, {"client_id", stale.clientId}};
            stale.state = "failed";
            stale.error = "find Mark as Read: Messages UI: the conversation offers no Mark as Read action (it offers: none)";
            stale.created = QDateTime::currentDateTimeUtc();
            old.store()->addOutbox(stale);
            QCOMPARE(old.store()->outbox().size(), 1);
        }
        Backend backend(config);
        QCOMPARE(backend.store()->outbox().size(), 0);
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.setWindowActive(true);
        backend.openChat(Tahoe);
        QTRY_COMPARE_WITH_TIMEOUT(mac.requests("chat.markRead").size(), 4, 20000);
        QTest::qWait(5000);
        QCOMPARE(mac.requests("chat.markRead").size(), 4); // bounded
        QVERIFY(backend.notice().isEmpty());
        QCOMPARE(backend.store()->outbox().size(), 0);
        backend.openChat(Maya);
        backend.openChat(Tahoe);
        QTRY_COMPARE_WITH_TIMEOUT(mac.requests("chat.markRead").size(), 5, 10000);
    }

    void showsAFailedReplyOnceUnderItsBubble() {
        FakeMac mac;
        Backend backend(mac.config({"--fail-writes", R"({"reply":1,"react":1})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        QTRY_VERIFY(backend.store()->messageCount(Maya) > 0);
        const QString guid = backend.store()->messages(Maya, 1).first().value("guid").toString();
        QCOMPARE(backend.sendReply(guid, 0, "sure"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().value(0).state, QString("failed"), 10000);
        QTRY_COMPARE(lastRow(backend.threadModel()).value("sendState").toString(), QString("failed"));
        QVERIFY(!lastRow(backend.threadModel()).value("error").toString().isEmpty());
        QVERIFY(backend.notice().isEmpty());
        // A tapback has no row of its own: its failure is a notice.
        backend.cancelOutbox(backend.store()->outbox().value(0).clientId);
        QCOMPARE(backend.react(guid, 0, "like"), QString());
        QTRY_VERIFY_WITH_TIMEOUT(!backend.notice().isEmpty(), 10000);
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

    void firstRunCountsLockedSendsAsWorking() {
        // While the Mac is locked banterd reports sends `unknown` and still
        // sends them; the checklist shouldn't wait on them.
        FakeMac mac;
        Backend backend(mac.config({"--caps", R"({"send.text":"unknown","send.file":"unknown","react":"locked","chat.markRead":"locked"})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        auto check = [&](const QString &title) {
            for (const QVariant &c : backend.checks())
                if (c.toMap().value("title").toString() == title)
                    return c.toMap();
            return QVariantMap();
        };
        QTRY_COMPARE(check("Send through Messages").value("state").toString(), QString("done"));
        QCOMPARE(check("Tapbacks, replies, edits, read").value("state").toString(), QString("waiting"));
    }

    void explainsAMissingGrantWithoutHolding() {
        // Rich actions need Accessibility on the Mac. Until someone turns it
        // on there, banter says so rather than holding them forever.
        FakeMac mac;
        Backend backend(mac.config({"--caps", R"({"send.text":"ok","react":"no_grant","reply":"no_grant","edit":"no_grant","unsend":"no_grant","chat.markRead":"no_grant","typing.set":"no_grant"})"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        QVERIFY(backend.needsAccessibility());
        QVERIFY(!backend.locked());
        backend.openChat(Maya);
        QTRY_VERIFY(backend.store()->messageCount(Maya) > 0);
        const QString guid = backend.store()->messages(Maya, 1).first().value("guid").toString();
        QVERIFY(backend.react(guid, 0, "love").contains("Accessibility"));
        QVERIFY(!backend.sendReply(guid, 0, "sure").isEmpty());
        QVERIFY(!backend.markRead(Maya).isEmpty());
        QCOMPARE(backend.store()->outbox().size(), 0);
        QCOMPARE(backend.heldCount(), 0);
        const QVariantMap actions = backend.messageActions(guid);
        QVERIFY(!actions.value("reactAvailable").toBool());
        QVERIFY(!actions.value("replyAvailable").toBool());
        QVERIFY(actions.value("reactNote").toString().contains("Accessibility"));
        // Plain messages still go.
        backend.sendText("on my way");
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("on my way"), 1, 10000);
        // Once granted, the actions are back.
        mac.inject({{"cmd", "capabilities"}, {"capabilities", QJsonObject{{"send.text", "ok"}, {"react", "ok"}, {"reply", "ok"}, {"chat.markRead", "ok"}}}});
        QTRY_VERIFY(!backend.needsAccessibility());
        QVERIFY(backend.messageActions(guid).value("reactAvailable").toBool());
    }

    void typingShowsWhoAndIsThrottled() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        const QString lisbon = "whatsapp:120363000000000001@g.us";
        auto preview = [&](const QString &guid) {
            for (const QVariantMap &row : backend.chatModel()->rows())
                if (row.value("guid").toString() == guid)
                    return row.value("preview").toString();
            return QString();
        };
        // A WhatsApp group names who's typing, in the list and in the thread.
        mac.inject({{"cmd", "typing"}, {"chat", lisbon}, {"who", "Inês Duarte"}});
        QTRY_COMPARE(preview(lisbon), QString("Inês is typing…"));
        backend.openChat(lisbon);
        QCOMPARE(backend.typingName(), QString("Inês"));
        // Without a name a group says someone; a 1:1 the person.
        mac.inject({{"cmd", "typing"}, {"chat", lisbon}});
        QTRY_COMPARE(preview(lisbon), QString("typing…"));
        QCOMPARE(backend.typingName(), QString("Someone"));
        mac.inject({{"cmd", "typing"}, {"chat", lisbon}, {"active", false}});
        QTRY_VERIFY(backend.typingName().isEmpty());
        mac.inject({{"cmd", "typing"}, {"chat", Maya}});
        QTRY_COMPARE(preview(Maya), QString("typing…"));

        // Outgoing: WhatsApp's isn't built, so nothing goes out for it.
        backend.setTyping(true);
        backend.setTyping(false);
        QTest::qWait(300);
        QCOMPARE(mac.requests("typing.set").size(), 0);
        // In Messages a burst of keystrokes sends one typing.set, and a stop
        // right after waits out the 2 s gap.
        backend.openChat(Maya);
        for (int i = 0; i < 5; ++i) {
            backend.setTyping(true);
            backend.setTyping(false);
            backend.setTyping(true);
        }
        QTRY_COMPARE(mac.requests("typing.set").size(), 1);
        backend.setTyping(false);
        QTest::qWait(600);
        QCOMPARE(mac.requests("typing.set").size(), 1);
        QTRY_COMPARE_WITH_TIMEOUT(mac.requests("typing.set").size(), 2, 4000);
        QCOMPARE(mac.requests("typing.set").last().value("params").toObject().value("on").toBool(), false);
        // Leaving the chat stops it at once.
        backend.setTyping(true);
        QTest::qWait(2100);
        QTRY_COMPARE(mac.requests("typing.set").size(), 3);
        backend.openChat(Dad);
        QTRY_COMPARE(mac.requests("typing.set").size(), 4);
        const QJsonObject stop = mac.requests("typing.set").last().value("params").toObject();
        QCOMPARE(stop.value("chat").toString(), Maya);
        QCOMPARE(stop.value("on").toBool(), false);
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

    void photosAndVideosShowWithoutACaption() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        auto attachmentNamed = [&](const QString &name) {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
                for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                    if (a.toMap().value("name") == name)
                        return a.toMap();
            return QVariantMap();
        };
        backend.openChat(Maya);
        QTRY_VERIFY_WITH_TIMEOUT(!attachmentNamed("IMG_4417.HEIC").isEmpty(), 10000);
        QVariantMap photo = attachmentNamed("IMG_4417.HEIC");
        QVERIFY(photo.value("image").toBool());
        QCOMPARE(photo.value("caption").toString(), QString());

        backend.openChat("iMessage;+;climb");
        QTRY_VERIFY_WITH_TIMEOUT(!attachmentNamed("ridge-permit.pdf").isEmpty(), 10000);
        const QVariantMap clip = attachmentNamed("C4D0F00D-5EED-4A11-B0B0-0000000000AA.mov");
        QVERIFY(clip.value("image").toBool());
        QVERIFY(clip.value("video").toBool());
        QCOMPARE(clip.value("caption").toString(), QString());
        QTRY_VERIFY_WITH_TIMEOUT(!backend.cache()->attachment("att-ridge-clip", "thumb").isEmpty(), 10000);
        const QVariantMap pdf = attachmentNamed("ridge-permit.pdf");
        QVERIFY(!pdf.value("image").toBool());
        QCOMPARE(pdf.value("label").toString(), QString("ridge-permit.pdf"));
        QCOMPARE(pdf.value("caption").toString(), QString());
        QCOMPARE(pdf.value("detail").toString(), QString("PDF · 242 KB"));
        QCOMPARE(pdf.value("kindMark").toString(), QString("PDF"));
        QVERIFY(!pdf.value("pagePreview").toBool());
    }

    void whatsAppPreviewsDocumentsAndLinks() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        auto attachment = [&](const QString &guid) {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
                for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                    if (a.toMap().value("guid") == guid)
                        return a.toMap();
            return QVariantMap();
        };
        auto linkRow = [&](const QString &url) {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i) {
                const QVariantMap row = backend.threadModel()->get(i);
                if (row.value("link").toMap().value("url") == url)
                    return row;
            }
            return QVariantMap();
        };

        // A photo and a video WhatsApp hasn't downloaded: its small previews stand in, at their
        // own shape, with no Download on the Mac (banterd can't do that for WhatsApp).
        backend.openChat("whatsapp:120363000000000001@g.us");
        QTRY_VERIFY_WITH_TIMEOUT(!attachment("whatsapp:att:tram").isEmpty(), 10000);
        QVariantMap photo = attachment("whatsapp:att:tram");
        QVERIFY(photo.value("image").toBool());
        QVERIFY(photo.value("standIn").toBool());
        QVERIFY(!photo.value("downloadable").toBool());
        QCOMPARE(photo.value("aspect").toDouble(), 0.75);
        QCOMPARE(photo.value("caption").toString(), QString("Not downloaded on the Mac yet"));
        QTRY_VERIFY_WITH_TIMEOUT(!attachment("whatsapp:att:tram").value("thumb").toString().isEmpty(), 10000);
        const QVariantMap video = attachment("whatsapp:att:river");
        QVERIFY(video.value("video").toBool());
        QVERIFY(video.value("standIn").toBool());
        QVERIFY(video.value("aspect").toDouble() > 1.7);

        // Documents: a card with WhatsApp's picture of the first page; one not on the Mac has
        // its kind instead, and no Download.
        backend.openChat("whatsapp:14155550166@s.whatsapp.net");
        QTRY_VERIFY_WITH_TIMEOUT(!attachment("whatsapp:att:itinerary").isEmpty(), 10000);
        const QVariantMap doc = attachment("whatsapp:att:itinerary");
        QVERIFY(!doc.value("image").toBool());
        QVERIFY(doc.value("pagePreview").toBool());
        QCOMPARE(doc.value("detail").toString(), QString("PDF · 234 KB"));
        QCOMPARE(doc.value("caption").toString(), QString());
        QTRY_VERIFY_WITH_TIMEOUT(!attachment("whatsapp:att:itinerary").value("thumb").toString().isEmpty(), 10000);
        const QVariantMap tickets = attachment("whatsapp:att:tickets");
        QVERIFY(!tickets.value("pagePreview").toBool());
        QVERIFY(!tickets.value("downloadable").toBool());
        QCOMPARE(tickets.value("caption").toString(), QString("Not downloaded on the Mac yet"));

        // Links: WhatsApp's preview with its image; a bare link still a card, its text folded in.
        QVariantMap ferry = linkRow("https://ferries.example.pt/cacilhas");
        QCOMPARE(ferry.value("link").toMap().value("title").toString(), QString("Cais do Sodré to Cacilhas: timetable"));
        QVERIFY(ferry.value("link").toMap().value("hasImage").toBool());
        QCOMPARE(ferry.value("text").toString(), QString());
        QTRY_VERIFY_WITH_TIMEOUT(!linkRow("https://ferries.example.pt/cacilhas").value("link").toMap().value("image").toString().isEmpty(), 10000);
        const QVariantMap menu = linkRow("https://example.pt/menu.pdf");
        QCOMPARE(menu.value("link").toMap().value("site").toString(), QString("example.pt"));
        QCOMPARE(menu.value("text").toString(), QString());
        QVERIFY(backend.threadModel()->rowCount() > 0);
        for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
            for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                QVERIFY2(a.toMap().value("guid") != "whatsapp:att:ferry-link", "a preview's image is never a file of its own");
    }

    void downloadsAPhotoOnTheMac() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        auto lake = [&] {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
                for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                    if (a.toMap().value("guid") == "att-lake")
                        return a.toMap();
            return QVariantMap();
        };
        backend.openChat(Climb);
        QTRY_VERIFY_WITH_TIMEOUT(!lake().isEmpty(), 10000);
        // Not on the Mac: its name, the caption, and Download on the Mac.
        QVERIFY(!lake().value("image").toBool());
        QCOMPARE(lake().value("label").toString(), QString("IMG_7031.HEIC"));
        QCOMPARE(lake().value("caption").toString(), QString("Not downloaded on the Mac yet"));
        QVERIFY(lake().value("downloadable").toBool());
        QString message;
        for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
            for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                if (a.toMap().value("guid") == "att-lake")
                    message = backend.threadModel()->get(i).value("guid").toString();
        QCOMPARE(backend.missingAttachment(message), QString("att-lake"));

        QCOMPARE(backend.downloadAttachment("att-lake"), QString());
        // Downloading… at once, and not offered again meanwhile.
        QCOMPARE(lake().value("caption").toString(), QString("Downloading on the Mac…"));
        QVERIFY(!lake().value("downloadable").toBool());
        QCOMPARE(backend.downloadAttachment("att-lake"), QString());
        // Then the photo, fetched like any other.
        QTRY_VERIFY_WITH_TIMEOUT(lake().value("image").toBool(), 10000);
        QCOMPARE(lake().value("caption").toString(), QString());
        QVERIFY(!lake().value("downloadable").toBool());
        QTRY_VERIFY_WITH_TIMEOUT(!backend.cache()->attachment("att-lake", "thumb").isEmpty(), 10000);
        QTRY_VERIFY(!lake().value("thumb").toString().isEmpty());
        QCOMPARE(backend.missingAttachment(message), QString());
        const QList<QJsonObject> asked = mac.requests("attachment.download");
        QCOMPARE(asked.size(), 1);
        QCOMPARE(asked[0].value("params").toObject().value("attachment").toString(), QString("att-lake"));
        QVERIFY(!asked[0].value("params").toObject().value("client_id").toString().isEmpty());
    }

    void downloadsByItselfInTheOpenChat() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        auto lake = [&] {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
                for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                    if (a.toMap().value("guid") == "att-lake")
                        return a.toMap();
            return QVariantMap();
        };
        // Not while banter isn't the focused window.
        backend.openChat(Climb);
        QTRY_VERIFY_WITH_TIMEOUT(!lake().isEmpty(), 10000);
        QTest::qWait(300);
        QCOMPARE(mac.requests("attachment.download").size(), 0);
        // Focused, with the chat open: asked for once, then the photo.
        backend.setWindowActive(true);
        QTRY_COMPARE_WITH_TIMEOUT(mac.requests("attachment.download").size(), 1, 10000);
        QTRY_VERIFY_WITH_TIMEOUT(lake().value("image").toBool(), 10000);
        QTest::qWait(300);
        QCOMPARE(mac.requests("attachment.download").size(), 1);
    }

    void saysWhenTheMacCantDownload() {
        auto lakeIn = [](Backend &backend) {
            for (int i = 0; i < backend.threadModel()->rowCount(); ++i)
                for (const QVariant &a : backend.threadModel()->get(i).value("attachments").toList())
                    if (a.toMap().value("guid") == "att-lake")
                        return a.toMap();
            return QVariantMap();
        };
        {
            // Messages on the Mac couldn't: it says so, and offers to try again.
            FakeMac mac;
            Backend backend(mac.config({"--download-fails"}));
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
            backend.openChat(Climb);
            QTRY_VERIFY_WITH_TIMEOUT(!lakeIn(backend).isEmpty(), 10000);
            QCOMPARE(backend.downloadAttachment("att-lake"), QString());
            QTRY_VERIFY_WITH_TIMEOUT(lakeIn(backend).value("caption").toString().contains("couldn't download it"), 10000);
            QVERIFY(lakeIn(backend).value("downloadable").toBool());
            QVERIFY(!lakeIn(backend).value("image").toBool());
        }
        {
            // Locked: said at once, nothing sent, nothing held.
            FakeMac mac;
            Backend backend(mac.config({"--caps", R"({"attachment.download":"locked"})"}));
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
            backend.openChat(Climb);
            QTRY_VERIFY_WITH_TIMEOUT(!lakeIn(backend).isEmpty(), 10000);
            QVERIFY(backend.downloadAttachment("att-lake").contains("locked"));
            QTest::qWait(300);
            QCOMPARE(mac.requests("attachment.download").size(), 0);
            QCOMPARE(backend.store()->outbox().size(), 0);
            QVERIFY(lakeIn(backend).value("downloadable").toBool());
        }
        {
            // A banterd from before attachment.download: explained, never sent.
            FakeMac mac;
            Backend backend(mac.config({"--caps", R"({"attachment.download":"not_built"})"}));
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
            QCOMPARE(backend.downloadAttachment("att-lake"), QString("banterd can't do this yet."));
            QCOMPARE(mac.requests("attachment.download").size(), 0);
        }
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

    void showsLinkPreviewsAsCards() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Climb);
        // A message that is only the link shows just the card, with its image and icon.
        int onlyLink = -1;
        QTRY_VERIFY_WITH_TIMEOUT((onlyLink = [&] {
            for (int i = 0; i < backend.threadModel()->count(); ++i)
                if (backend.threadModel()->get(i).value("link").toMap().value("url") == "https://trails.example.com/ridge-loop")
                    return i;
            return -1;
        }()) >= 0, 10000);
        QVariantMap row = backend.threadModel()->get(onlyLink);
        QCOMPARE(row.value("text").toString(), QString());
        QCOMPARE(row.value("link").toMap().value("title").toString(), QString("Ridge Loop: 9 miles, two lakes, one long climb"));
        QCOMPARE(row.value("link").toMap().value("site").toString(), QString("Example Trails"));
        QVERIFY(row.value("link").toMap().value("hasImage").toBool());
        QTRY_VERIFY_WITH_TIMEOUT(!backend.cache()->attachment("att-trail", "thumb").isEmpty(), 10000);
        QTRY_VERIFY_WITH_TIMEOUT(!backend.cache()->attachment("att-trail-icon", "thumb").isEmpty(), 10000);
        QTRY_VERIFY(!backend.threadModel()->get(onlyLink).value("link").toMap().value("image").toString().isEmpty());
        // Text around the link stays; a preview without an image is a text-only card.
        int withText = rowWithText(backend, "parking's here https://parks.example.org/north-lot");
        QVERIFY(withText >= 0);
        row = backend.threadModel()->get(withText);
        QCOMPARE(row.value("link").toMap().value("url").toString(), QString("https://parks.example.org/north-lot"));
        QVERIFY(!row.value("link").toMap().value("hasImage").toBool());
        QVERIFY(row.value("link").toMap().value("image").toString().isEmpty());
        // Ordinary messages carry no card, and replies and tapbacks are offered for links.
        QVERIFY(backend.threadModel()->get(rowWithText(backend, "the new gym has a sauna but it's always full after 6")).value("link").toMap().isEmpty());
        const QVariantMap actions = backend.messageActions(backend.threadModel()->get(onlyLink).value("guid").toString());
        QVERIFY(actions.value("reactAvailable").toBool());
        QVERIFY(actions.value("replyAvailable").toBool());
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

    // Someone reacting to one of mine puts the chat on top, shows the reaction as
    // its preview, and notifies, as Messages and WhatsApp do.
    void aReactionPutsTheChatOnTopAndNotifies() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        RowsModel *chats = backend.chatModel();
        // Priya's chat: low in the list, its last message mine.
        const QString chat = "iMessage;-;priya";
        const QString text = "sent the deck, the pricing slide is still rough";
        // Something newer elsewhere, so Priya's chat isn't on top before her reaction.
        mac.inject({{"cmd", "incoming"}, {"chat", Tahoe}, {"text", "leaving in 10"}, {"sender", "jonah"}});
        QTRY_COMPARE_WITH_TIMEOUT(chats->indexOf(Tahoe), 0, 10000);
        const int before = chats->indexOf(chat);
        QVERIFY(before > 0);
        const bool group = chats->get(before).value("isGroup").toBool();
        const int unread = chats->get(before).value("unread").toInt();

        mac.inject({{"cmd", "reaction"}, {"chat", chat}, {"sender", "priya"}, {"kind", "love"}});
        QTRY_COMPARE_WITH_TIMEOUT(chats->indexOf(chat), 0, 10000);
        const QString loved = QString("Loved “%1”").arg(text.simplified().length() > 60 ? text.simplified().left(59) + "…" : text.simplified());
        QVERIFY(!group);
        QCOMPARE(chats->get(0).value("preview").toString(), loved);
        const Notifier::Note note = backend.notifier()->last();
        QCOMPARE(note.chat, chat);
        QCOMPARE(note.body, loved);
        QCOMPARE(note.summary, QString("Priya Raman"));
        // Unread counts messages, not reactions.
        QCOMPARE(chats->get(0).value("unread").toInt(), unread);
    }

    // Messages in iCloud writes history it syncs down later with higher ROWIDs than
    // newer messages: threads and their pages go by time, so the newest stay newest.
    void threadsGoByTimeNotRowid() {
        FakeMac mac;
        const QString newest = "7 works. I'll grab coffee on the way";
        {
            Backend backend(mac.config());
            backend.notifier()->setEnabled(false);
            backend.start();
            QVERIFY(waitLive(backend));
            backend.openChat(Maya);
            QTRY_VERIFY(rowWithText(backend, newest) >= 0);
            mac.inject({{"cmd", "history"}, {"chat", Maya}, {"count", 60}, {"text", "from 2018"}});
            QTRY_VERIFY_WITH_TIMEOUT(rowWithText(backend, "from 2018 59") >= 0, 10000);
            QVERIFY(rowWithText(backend, "from 2018 59") < rowWithText(backend, newest));
            QCOMPARE(Store::messageText(backend.store()->chat(Maya).value("last_message").toObject()), newest);
        }
        // A fresh mirror pages in from the Mac: its first page is the newest in time.
        Config fresh = mac.config();
        fresh.dataDirectory = mac.dir.path() + "/data-fresh";
        Backend backend(fresh);
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        QTRY_VERIFY_WITH_TIMEOUT(rowWithText(backend, newest) >= 0, 10000);
        QVERIFY(rowWithText(backend, "from 2018 0") < 0); // the oldest are a page back
        QVERIFY(rowWithText(backend, "from 2018 59") < rowWithText(backend, newest));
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

    // New conversations -------------------------------------------------------------

    void normalizesHandlesAsMessagesDoes() {
        QCOMPARE(Backend::normalizeHandle("(415) 555-0144"), QString("+14155550144"));
        QCOMPARE(Backend::normalizeHandle("1 415 555 0144"), QString("+14155550144"));
        QCOMPARE(Backend::normalizeHandle("+44 20 7946 0958"), QString("+442079460958"));
        QCOMPARE(Backend::normalizeHandle(" Noor.Haddad@Example.com "), QString("noor.haddad@example.com"));
        QCOMPARE(Backend::normalizeHandle("tel:+14155550144"), QString("+14155550144"));
        QCOMPARE(Backend::normalizeHandle("72166"), QString("72166"));
        QCOMPARE(Backend::normalizeHandle("Sam"), QString());
        QCOMPARE(Backend::normalizeHandle("12"), QString());
        QCOMPARE(Backend::normalizeHandle("someone@nowhere"), QString());
        QCOMPARE(Backend::handleKey("+14155550144"), Backend::handleKey("4155550144"));
    }

    void newMessageFindsTheChatTheyAlreadyHave() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.openChat(Maya);
        backend.startCompose();
        QVERIFY(backend.composing());
        QCOMPARE(backend.currentChat(), QString());
        // Dad's number, typed as people type it.
        QCOMPARE(backend.addRecipient("415 555 0133"), QString());
        QCOMPARE(backend.currentChat(), Dad);
        // Jonah, Priya and Lena are Tahoe crew, in any order.
        backend.removeRecipient();
        QCOMPARE(backend.addRecipient("+14155550122"), QString());
        QCOMPARE(backend.currentChat(), Priya());
        // Priya and Lena have no group of just the two of them.
        QCOMPARE(backend.addRecipient("lena.fischer@example.com"), QString());
        QVERIFY(backend.currentChat().startsWith("new:"));
        QVERIFY(backend.currentChatInfo().value("isNew").toBool());
        QCOMPARE(backend.addRecipient("4155550111"), QString());
        QCOMPARE(backend.currentChat(), Tahoe);
        QCOMPARE(backend.recipients().size(), 3);
        QCOMPARE(backend.recipients().at(1).toMap().value("name").toString(), QString("Lena Fischer"));
        // Twice is once; a name alone isn't a handle.
        QCOMPARE(backend.addRecipient("+1 (415) 555-0111"), QString());
        QCOMPARE(backend.recipients().size(), 3);
        QVERIFY(!backend.addRecipient("Lena").isEmpty());
        // Sending to a chat that exists is a plain send in it.
        QCOMPARE(backend.sendCompose("save me a seat"), QString());
        QVERIFY(!backend.composing());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 10000);
        QCOMPARE(mac.requests("chat.create").size(), 0);
        QCOMPARE(mac.requests("send.text").size(), 1);
        QCOMPARE(localMessagesWithText(backend.store(), Tahoe, "save me a seat"), 1);
        // esc goes back where it was.
        backend.startCompose();
        backend.cancelCompose();
        QCOMPARE(backend.currentChat(), Tahoe);
        QVERIFY(!backend.composing());
    }

    void newMessageSuggestsPeopleFromChatsAndContacts() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.startCompose();
        auto names = [&] {
            QStringList list;
            for (const QVariant &s : backend.suggestions())
                list << s.toMap().value("name").toString();
            return list;
        };
        QVERIFY(!backend.suggestions().isEmpty());
        backend.searchRecipients("sa");
        QVERIFY(names().contains("Sam Ortiz"));
        QVERIFY(names().contains("Saul Navarro"));
        // Noor has no chat yet: only Contacts on the Mac knows them.
        backend.searchRecipients("noor");
        QTRY_VERIFY_WITH_TIMEOUT(names().contains("Noor Haddad"), 10000);
        // A number typed out comes first, as it is.
        backend.searchRecipients("+1 628 555 0100");
        QCOMPARE(backend.suggestions().first().toMap().value("handle").toString(), QString("+16285550100"));
        QVERIFY(backend.suggestions().first().toMap().value("raw").toBool());
        // Someone picked isn't offered again.
        QCOMPARE(backend.addRecipient("+14155550144", "Sam Ortiz"), QString());
        backend.searchRecipients("sa");
        QVERIFY(!names().contains("Sam Ortiz"));
    }

    void newMessageStartsAGroup() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        QTRY_VERIFY_WITH_TIMEOUT(backend.chatModel()->count() >= 10, 10000);
        const int chats = backend.chatModel()->count();
        backend.startCompose();
        QCOMPARE(backend.addRecipient("+14155550144", "Sam Ortiz"), QString());
        QCOMPARE(backend.addRecipient("noor.haddad@example.com", "Noor Haddad"), QString());
        const QString key = backend.currentChat();
        QVERIFY(key.startsWith("new:"));
        QCOMPARE(backend.currentChatInfo().value("isNew").toBool(), true);
        // Nothing to send to until it exists.
        QVERIFY(!backend.sendFile(QFINDTESTDATA("banter_tests.cpp")).isEmpty());

        QCOMPARE(backend.sendCompose("first one here"), QString());
        QVERIFY(!backend.composing());
        // Shown at once, before the Mac confirms.
        QTRY_VERIFY(backend.threadModel()->count() >= 1);
        QTRY_VERIFY_WITH_TIMEOUT(!backend.currentChat().startsWith("new:"), 10000);
        const QString chat = backend.currentChat();
        QVERIFY(chat.startsWith("iMessage;+;"));
        QTRY_COMPARE(backend.chatModel()->count(), chats + 1);
        QCOMPARE(backend.store()->outbox().size(), 0);
        QCOMPARE(localMessagesWithText(backend.store(), chat, "first one here"), 1);
        QCOMPARE(mac.serverMessagesWithText("first one here"), 1);
        const auto creates = mac.requests("chat.create");
        QCOMPARE(creates.size(), 1);
        const QJsonArray to = creates.first().value("params").toObject().value("to").toArray();
        QCOMPARE(to.size(), 2);
        QCOMPARE(to.at(0).toString(), QString("+14155550144"));
        QCOMPARE(to.at(1).toString(), QString("noor.haddad@example.com"));
        QVERIFY(backend.recipients().isEmpty());
        // Then it's a chat like any other.
        QCOMPARE(backend.sendText("and another"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(mac.serverMessagesWithText("and another"), 1, 10000);
        QCOMPARE(mac.requests("chat.create").size(), 1);
    }

    void newMessageWaitsOfflineForTheMac() {
        FakeMac mac;
        Backend backend(mac.config({"--fail", "ssh: connect to host workstation port 22: Network is unreachable"}));
        backend.notifier()->setEnabled(false);
        backend.start();
        QTRY_COMPARE_WITH_TIMEOUT(backend.connectionState(), QString("offline"), 10000);
        backend.startCompose();
        QCOMPARE(backend.addRecipient("+14155550144", "Sam Ortiz"), QString());
        QCOMPARE(backend.addRecipient("noor.haddad@example.com"), QString());
        QCOMPARE(backend.sendCompose("see you both there"), QString());
        QCOMPARE(backend.store()->outbox().size(), 1);
        QCOMPARE(backend.store()->outbox().first().method, QString("chat.create"));
        QTRY_VERIFY(backend.threadModel()->count() >= 1);
        // One chat is started once: what follows waits for it.
        QCOMPARE(backend.sendText("bringing snacks"), QString("Wait for the first message to start this chat."));
        QCOMPARE(backend.store()->outbox().size(), 1);
    }

    void newMessageOffersATextMessageWithoutIMessage() {
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.start();
        QVERIFY(waitLive(backend));
        backend.startCompose();
        // In the fake, +1 555 numbers take only text messages.
        QCOMPARE(backend.addRecipient("+1 555 010 0200"), QString());
        QCOMPARE(backend.sendCompose("is this the right number?"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().value(0).state, QString("failed"), 10000);
        const OutboxItem failed = backend.store()->outbox().first();
        QVERIFY(failed.error.contains("text message"));
        QCOMPARE(failed.params.value("allow_sms").toBool(), true);
        QCOMPARE(mac.serverMessagesWithText("is this the right number?"), 0);
        // ↵ on it sends it as a text message, under the same client_id.
        backend.retryOutbox(failed.clientId);
        QTRY_COMPARE_WITH_TIMEOUT(backend.store()->outbox().size(), 0, 10000);
        QVERIFY(backend.currentChat().startsWith("SMS;-;"));
        QCOMPARE(mac.serverMessagesWithText("is this the right number?"), 1);
        const auto creates = mac.requests("chat.create");
        QCOMPARE(creates.size(), 2);
        QCOMPARE(creates.at(0).value("params").toObject().value("client_id"),
                 creates.at(1).value("params").toObject().value("client_id"));
    }

    void ctrlNStartsANewMessageFromTheKeyboard() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false);
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));
        backend.openChat(Dad);

        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier);
        QTRY_VERIFY(backend.composing());
        auto *to = window->findChild<QQuickItem *>("toField");
        QVERIFY(to);
        QTRY_VERIFY(to->hasActiveFocus());
        typeInto(window, "sam");
        QTest::keyClick(window, Qt::Key_Return);
        QCOMPARE(backend.recipients().size(), 1);
        QCOMPARE(backend.recipients().first().toMap().value("name").toString(), QString("Sam Ortiz"));
        typeInto(window, "6285550188,");
        QCOMPARE(backend.recipients().size(), 2);
        QCOMPARE(to->property("text").toString(), QString());
        // Backspace on an empty field takes the last person back.
        QTest::keyClick(window, Qt::Key_Backspace);
        QCOMPARE(backend.recipients().size(), 1);
        typeInto(window, "noor.haddad@example.com");
        QTest::keyClick(window, Qt::Key_Return);
        QCOMPARE(backend.recipients().size(), 2);
        QVERIFY(backend.currentChat().startsWith("new:"));
        QVERIFY(window->title().contains("Sam"));

        QTest::keyClick(window, Qt::Key_Tab);
        typeInto(window, "dinner thursday?");
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY_WITH_TIMEOUT(backend.currentChat().startsWith("iMessage;+;"), 10000);
        QCOMPARE(mac.serverMessagesWithText("dinner thursday?"), 1);
        QVERIFY(!backend.composing());

        // esc from the To row goes back to the chat it started from.
        backend.openChat(Dad);
        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier);
        QTRY_VERIFY(to->hasActiveFocus());
        QTest::keyClick(window, Qt::Key_Escape);
        QVERIFY(!backend.composing());
        QCOMPARE(backend.currentChat(), Dad);
        QCoreApplication::removeTranslator(&translator);
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void rightClickAndArrowsPickMessages() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false);
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        backend.openChat("iMessage;+;tahoe");

        auto *thread = item(window->contentItem(), "thread");
        auto *list = item(window->contentItem(), "messages");
        QVERIFY(thread && list);
        QTRY_VERIFY(list->property("count").toInt() > 0);
        const int last = list->property("count").toInt() - 1;
        QQuickItem *row = nullptr;
        QTRY_VERIFY(QMetaObject::invokeMethod(list, "itemAtIndex", Q_RETURN_ARG(QQuickItem *, row), Q_ARG(int, last)) && row);
        QCOMPARE(thread->property("picked").toInt(), -1);
        const QPoint centre = row->mapToScene(QPointF(row->width() / 2, row->height() / 2)).toPoint();
        QTest::mouseClick(window, Qt::RightButton, {}, centre);
        QTRY_COMPARE(thread->property("picked").toInt(), last);

        // From the keyboard: esc back to typing, ↑ from the empty box picks the
        // newest message, ↑ again the one before, ↓ twice back to typing.
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_COMPARE(thread->property("picked").toInt(), -1);
        QTest::keyClick(window, Qt::Key_Up);
        QTRY_COMPARE(thread->property("picked").toInt(), last);
        QTest::keyClick(window, Qt::Key_Up);
        QTRY_VERIFY(thread->property("picked").toInt() < last);
        QVERIFY(thread->property("picked").toInt() >= 0);
        QTest::keyClick(window, Qt::Key_Down);
        QTRY_COMPARE(thread->property("picked").toInt(), last);
        QTest::keyClick(window, Qt::Key_Down);
        QTRY_COMPARE(thread->property("picked").toInt(), -1);

        // c copies the picked message, says so beside it, and lets go of it.
        QTest::keyClick(window, Qt::Key_Up);
        QTRY_COMPARE(thread->property("picked").toInt(), last);
        QTest::keyClick(window, Qt::Key_C);
        QTRY_COMPARE(thread->property("picked").toInt(), -1);
        QVERIFY(!QGuiApplication::clipboard()->text().isEmpty());
        QCOMPARE(thread->property("flashText").toString(), QString("Copied"));
        QVERIFY(!thread->property("flashGuid").toString().isEmpty());
        QVERIFY(backend.notice().isEmpty());
        QTRY_COMPARE(row->property("flash").toString(), QString("Copied"));
        QCoreApplication::removeTranslator(&translator);
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void photosOpenInTheLightbox() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false);
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));
        backend.openChat("iMessage;-;maya.okafor@icloud.com");

        auto *thread = item(window->contentItem(), "thread");
        auto *box = item(window->contentItem(), "lightbox");
        QVERIFY(thread && box);
        QVERIFY(!box->isVisible());
        // Once the thread has loaded, the photo opens.
        QTRY_VERIFY_WITH_TIMEOUT([&] {
            QMetaObject::invokeMethod(thread, "imageRequested", Q_ARG(QString, "att-cabin"));
            return box->isVisible();
        }(), 10000);
        // The full-size image arrives from the Mac and loads.
        auto *full = item(box, "lightboxImage");
        QVERIFY(full);
        QTRY_VERIFY_WITH_TIMEOUT(!full->property("source").toString().isEmpty(), 10000);
        QTRY_COMPARE_WITH_TIMEOUT(full->property("status").toInt(), 1 /* Image.Ready */, 10000);
        QCOMPARE(full->property("fillMode").toInt(), 1 /* Image.PreserveAspectFit */);
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!box->isVisible());
        QCoreApplication::removeTranslator(&translator);
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void videosPlayInTheLightbox() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false);
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));
        backend.openChat("iMessage;+;climb");

        auto *thread = item(window->contentItem(), "thread");
        auto *box = item(window->contentItem(), "lightbox");
        QVERIFY(thread && box);
        // A video opens in the lightbox, not another app.
        QTRY_VERIFY_WITH_TIMEOUT([&] {
            QMetaObject::invokeMethod(thread, "imageRequested", Q_ARG(QString, "att-ridge-clip"));
            return box->isVisible();
        }(), 10000);
        QVERIFY(box->property("isVideo").toBool());
        auto *player = box->findChild<QObject *>("lightboxPlayer");
        QVERIFY(player);
        // The clip arrives from the Mac and plays by itself.
        QTRY_VERIFY_WITH_TIMEOUT(!player->property("source").toUrl().isEmpty(), 10000);
        QTRY_COMPARE_WITH_TIMEOUT(player->property("playbackState").toInt(), 1 /* PlayingState */, 10000);
        QVERIFY(player->property("duration").toLongLong() > 0);
        // Space pauses it rather than closing the lightbox.
        QTest::keyClick(window, Qt::Key_Space);
        QTRY_COMPARE(player->property("playbackState").toInt(), 2 /* PausedState */);
        QVERIFY(box->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!box->isVisible());
        QCOMPARE(player->property("playbackState").toInt(), 0 /* StoppedState */);
        QCoreApplication::removeTranslator(&translator);
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    // In one column, "/" opens search whether nothing was ever open, search or
    // help just closed, or a chat was just left with Esc.
    void slashSearchesInTheNarrowLayout() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false);
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        window->resize(600, 800);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        QTRY_VERIFY(!window->property("narrow").isNull() && window->property("narrow").toBool());
        auto *search = window->findChild<QQuickItem *>("search");
        auto *help = window->findChild<QQuickItem *>("help");
        QVERIFY(search && help);
        if (!backend.currentChat().isEmpty()) {
            QTest::keyClick(window, Qt::Key_Escape); // back to the list
            QTRY_VERIFY(backend.currentChat().isEmpty());
        }

        auto slashOpensSearch = [&]() {
            QTest::keyClick(window, '/');
            QTRY_VERIFY(search->isVisible());
            QTest::keyClick(window, Qt::Key_Escape);
            QTRY_VERIFY(!search->isVisible());
        };
        slashOpensSearch();
        slashOpensSearch(); // and again, right after search closed

        QTest::keyClick(window, '?');
        QTRY_VERIFY(help->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!help->isVisible());
        slashOpensSearch();

        // Into a chat and back out with Esc.
        QTest::keyClick(window, Qt::Key_Down);
        QTRY_VERIFY(!backend.currentChat().isEmpty());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(backend.currentChat().isEmpty());
        slashOpensSearch();
    }

    void closingTheWindowKeepsBanterRunning() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        FakeMac mac;
        Backend backend(mac.config());
        backend.notifier()->setEnabled(false);
        backend.store()->setMeta("setup_done", "1");
        AppController controller(false); // started with a window, not --background
        backend.start();
        QVERIFY(waitLive(backend));

        QQmlApplicationEngine engine;
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("app", &controller);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        QSignalSpy quit(qApp, &QCoreApplication::aboutToQuit);
        // Closing hides the window; banter stays up for notifications.
        window->close();
        QTRY_VERIFY(!window->isVisible());
        QTest::qWait(200);
        QCOMPARE(quit.count(), 0);
        QCOMPARE(backend.connectionState(), QString("live"));
        // Launching banter again (Activate over D-Bus) brings it back.
        emit controller.activateRequested();
        QTRY_VERIFY(window->isVisible());
        QCoreApplication::removeTranslator(&translator);
    }

private:
    static QString Priya() { return "iMessage;-;priya"; }
};

QTEST_MAIN(BanterTests)
#include "banter_tests.moc"
