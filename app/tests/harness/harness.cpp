// The screenshot harness: banter's own Main.qml, offscreen, connected to the
// fake banterd and its made-up people, in a temporary data directory. It never
// reads the real mirror or cache and never posts a desktop notification.
//
//   banter_harness --scenario main --theme ponzu-dark --out DIR

#include <QCommandLineParser>
#include <QDir>
#include <QFile>
#include <QGuiApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QTemporaryDir>
#include <QTest>
#include <QTextStream>

#include "appcontroller.h"
#include "backend.h"
#include "rowsmodel.h"
#include "store.h"
#include "theme.h"
#include "translator.h"

static const char *Now = "2026-12-04T14:17:30Z";

static bool waitFor(const std::function<bool()> &condition, int timeoutMs = 10000) {
    QElapsedTimer timer;
    timer.start();
    while (!condition()) {
        if (timer.elapsed() > timeoutMs)
            return false;
        QTest::qWait(20);
    }
    return true;
}

static void typeText(QWindow *window, const QString &text) {
    for (const QChar c : text)
        QTest::keyClick(window, c.toLatin1());
}

static int rowWithText(Backend &backend, const QString &text) {
    const auto &rows = backend.threadModel()->rows();
    for (int i = 0; i < rows.size(); ++i)
        if (rows.at(i).value("text").toString() == text)
            return i;
    return -1;
}

int main(int argc, char *argv[]) {
    qputenv("QT_QPA_PLATFORM", "offscreen");
    qputenv("QT_FORCE_STDERR_LOGGING", "1");
    qputenv("TZ", "UTC");
    qputenv("BANTER_NOW", Now);
    QGuiApplication app(argc, argv);
    app.setApplicationName("banter");
    app.setApplicationVersion("0.1.0");

    QCommandLineParser parser;
    QCommandLineOption scenarioOption("scenario", "Scenario.", "name", "main");
    QCommandLineOption themeOption("theme", "Omarchy theme directory name, or none.", "name", "none");
    QCommandLineOption outOption("out", "Output directory.", "dir", ".");
    QCommandLineOption sizeOption("size", "Window size, WxH.", "size");
    parser.addOptions({scenarioOption, themeOption, outOption, sizeOption});
    parser.process(app);
    const QString scenario = parser.value(scenarioOption);

    QTemporaryDir tmp;
    const QString current = tmp.path() + "/current";
    QDir().mkpath(current);
    if (parser.value(themeOption) != "none") {
        const QString themeDir = QDir::homePath() + "/.config/omarchy/themes/" + parser.value(themeOption);
        if (!QFile::link(themeDir, current + "/theme")) {
            QTextStream(stderr) << "harness: no theme at " << themeDir << "\n";
            return 1;
        }
    }

    QStringList fake{"python3", BANTER_SOURCE "/tests/fake/fake-banterd", "--state", tmp.path() + "/state.json",
                     "--control", tmp.path(), "--now", Now};
    QSize size(1270, 1000);
    if (scenario == "main" || scenario == "narrow")
        fake << "--typing" << "iMessage;-;maya.okafor@icloud.com";
    if (scenario == "locked")
        fake << "--caps" << R"({"react":"locked","reply":"locked","edit":"locked","unsend":"locked","chat.markRead":"locked"})";
    if (scenario == "grant")
        fake << "--caps" << R"({"send.text":"ok","send.file":"ok","react":"no_grant","reply":"no_grant","edit":"no_grant","unsend":"no_grant","chat.markRead":"no_grant","typing.set":"no_grant"})";
    if (scenario == "firstrun")
        fake << "--caps" << R"({"send.text":"no_grant","react":"not_built","reply":"not_built","edit":"not_built","unsend":"not_built","chat.markRead":"not_built","typing.set":"not_built"})";
    if (scenario == "narrow")
        size = QSize(620, 1000);
    else if (scenario != "main" && scenario != "whatsapp")
        size = QSize(900, 620);
    if (scenario == "quickreply" || scenario == "links" || scenario == "download" || scenario == "whatsapp-media")
        size = QSize(1270, 1000);
    if (parser.isSet(sizeOption)) {
        const QStringList wh = parser.value(sizeOption).split('x');
        size = QSize(wh.value(0).toInt(), wh.value(1).toInt());
    }

    Config config;
    config.command = fake;
    config.dataDirectory = tmp.path() + "/data";
    config.cacheDirectory = tmp.path() + "/cache";
    config.host = "workstation";

    QQuickStyle::setStyle("Material");
    Translator translator(tmp.path() + "/language", ":/i18n");
    app.installTranslator(&translator);
    Theme theme(current);
    Backend backend(config);
    backend.notifier()->setEnabled(false);
    if (scenario != "firstrun")
        backend.store()->setMeta("setup_done", "1");
    AppController controller(false);

    QQmlApplicationEngine engine;
    engine.rootContext()->setContextProperty("translator", &translator);
    engine.rootContext()->setContextProperty("theme", &theme);
    engine.rootContext()->setContextProperty("backend", &backend);
    engine.rootContext()->setContextProperty("app", &controller);
    engine.load(QUrl("qrc:/Main.qml"));
    if (engine.rootObjects().isEmpty())
        return 1;
    auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
    window->resize(size);
    window->requestActivate();

    bool synced = false;
    QObject::connect(&backend, &Backend::synced, [&] { synced = true; });
    backend.start();
    if (!waitFor([&] { return synced; })) {
        QTextStream(stderr) << "harness: never synced: " << backend.lastError() << "\n";
        return 1;
    }

    QObject *thread = window->findChild<QObject *>("thread");
    const QString maya = "iMessage;-;maya.okafor@icloud.com", tahoe = "iMessage;+;tahoe", dad = "iMessage;-;dad";
    auto open = [&](const QString &chat) {
        backend.openChat(chat);
        QMetaObject::invokeMethod(thread, "focusComposer");
        QTest::qWait(400);
    };
    auto pick = [&](const QString &text) {
        const int index = rowWithText(backend, text);
        QMetaObject::invokeMethod(thread, "pick", Q_ARG(QVariant, index));
    };
    QQuickWindow *grab = window;

    if (scenario == "main" || scenario == "narrow") {
        open(maya);
        if (scenario == "main") {
            pick("the cabin has a sauna btw");
            QMetaObject::invokeMethod(thread, "doAction", Q_ARG(QVariant, "reply"), Q_ARG(QVariant, QVariant()));
            typeText(window, "then I'm bringing the good speaker");
        }
    } else if (scenario == "whatsapp") {
        // A WhatsApp group open in the one list: its network's mark on each preview, theme colours.
        open("whatsapp:120363000000000001@g.us");
        typeText(window, "booking the hotel tonight");
    } else if (scenario == "links") {
        open("iMessage;+;climb");
    } else if (scenario == "whatsapp-media") {
        // WhatsApp's link previews (a small image beside the title; a bare link's card) and
        // documents (WhatsApp's picture of the first page; one the Mac doesn't have).
        open("whatsapp:14155550166@s.whatsapp.net");
        QTest::qWait(800);
    } else if (scenario == "lightbox-standin") {
        // A WhatsApp photo the Mac doesn't have: its small preview, at the photo's shape.
        open("whatsapp:120363000000000001@g.us");
        QTest::qWait(800);
        QMetaObject::invokeMethod(thread, "imageRequested", Q_ARG(QString, "whatsapp:att:tram"));
    } else if (scenario == "download") {
        // A photo the Mac never downloaded, picked: Download on the Mac, with its key.
        open("iMessage;+;climb");
        const QList<QVariantMap> rows = backend.threadModel()->rows();
        for (int i = 0; i < rows.size(); ++i)
            for (const QVariant &a : rows.at(i).value("attachments").toList())
                if (a.toMap().value("guid") == "att-lake")
                    QMetaObject::invokeMethod(thread, "pick", Q_ARG(QVariant, i));
    } else if (scenario == "actions") {
        open(maya);
        pick("leaving at 6:30 tonight, I'll pick you up");
    } else if (scenario == "thread-photo" || scenario == "lightbox") {
        // A photo in the thread, whole; then open in the lightbox.
        open(maya);
        if (scenario == "lightbox") {
            QTest::qWait(800);
            QMetaObject::invokeMethod(thread, "imageRequested", Q_ARG(QString, "att-cabin"));
        }
    } else if (scenario == "lightbox-video") {
        // A video plays in the lightbox; paused partway so the scrubber shows.
        open("iMessage;+;climb");
        QTest::qWait(800);
        QMetaObject::invokeMethod(thread, "imageRequested", Q_ARG(QString, "att-ridge-clip"));
        QTest::qWait(1500);
        QTest::keyClick(window, Qt::Key_Space);
        QTest::keyClick(window, Qt::Key_Comma);
    } else if (scenario == "longreply") {
        // Replying to a long, many-lined message: the bar above the composer stays one line.
        open(maya);
        thread->setProperty("replyTo", QVariantMap{{"guid", "x"}, {"part", 0}, {"sender", "Maya"},
            {"text", "ok so here's the plan for saturday:\n1. leave by 7 so we beat the traffic over the pass\n2. stop in truckee for chains if it's snowing\n3. groceries at the safeway in tahoe city, I'll send a list\nand someone needs to grab the second cooler"}});
        QMetaObject::invokeMethod(thread, "focusComposer");
    } else if (scenario == "copied") {
        // c on a message: "Copied" beside it, and the pick let go.
        open(maya);
        pick("can we make it 7? I have a 5:30 call that always runs long");
        QTest::qWait(1200);
        QMetaObject::invokeMethod(thread, "doAction", Q_ARG(QVariant, "copy"), Q_ARG(QVariant, QVariant()));
        // Grab while it shows: the common wait below would outlast it.
        QTest::qWait(300);
        QDir().mkpath(parser.value(outOption));
        const QString shot = parser.value(outOption) + "/copied-" + parser.value(themeOption) + ".png";
        if (!grab->grabWindow().save(shot))
            return 1;
        QTextStream(stdout) << shot << "\n";
        return 0;
    } else if (scenario == "grant") {
        open(maya);
        pick("leaving at 6:30 tonight, I'll pick you up");
    } else if (scenario == "locked") {
        open(tahoe);
        backend.react(backend.threadModel()->rows().at(rowWithText(backend, "who's bringing the second cooler, mine has a crack in it")).value("guid").toString(), 0, "like");
        backend.sendText("I've got one, I'll bring it");
        QTest::qWait(600);
    } else if (scenario == "offline") {
        open(dad);
        backend.connection()->stop();
        backend.connection()->setArgv({"python3", BANTER_SOURCE "/tests/fake/fake-banterd", "--state",
                                       tmp.path() + "/state.json", "--fail",
                                       "ssh: connect to host workstation port 22: Operation timed out"});
        backend.connection()->start();
        waitFor([&] { return backend.connectionState() == "offline"; });
        typeText(window, "made it, roads were fine the whole way");
        QTest::keyClick(window, Qt::Key_Return);
        QTest::qWait(1200);
    } else if (scenario == "firstrun") {
        QTest::qWait(300);
    } else if (scenario == "search") {
        open(maya);
        QObject *search = window->findChild<QObject *>("search");
        QMetaObject::invokeMethod(search, "show", Q_ARG(QVariant, false));
        typeText(window, "sauna");
        QTest::qWait(800);
    } else if (scenario == "compose") {
        // ctrl n: two people picked, a third being looked up.
        open(maya);
        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier);
        QTest::qWait(300);
        typeText(window, "sam");
        QTest::keyClick(window, Qt::Key_Return);
        typeText(window, "noor");
        QTest::qWait(800);
        QTest::keyClick(window, Qt::Key_Return);
        typeText(window, "pri");
        QTest::qWait(600);
    } else if (scenario == "keys") {
        open(maya);
        window->findChild<QObject *>("help")->setProperty("visible", true);
    } else if (scenario == "quickreply") {
        open(maya);
        QObject *quick = window->findChild<QObject *>("quickReply");
        QMetaObject::invokeMethod(quick, "open", Q_ARG(QVariant, tahoe));
        grab = qobject_cast<QQuickWindow *>(quick);
        QTest::qWait(200);
        typeText(grab, "I've got one, I'll bring it");
    } else {
        QTextStream(stderr) << "harness: unknown scenario " << scenario << "\n";
        return 1;
    }

    // Photos and thumbnails arrive in chunks; give them a moment to land.
    QTest::qWait(1500);
    const QImage image = grab->grabWindow();
    const QString out = parser.value(outOption) + "/" + scenario + "-" + parser.value(themeOption) + ".png";
    QDir().mkpath(parser.value(outOption));
    if (image.isNull() || !image.save(out)) {
        QTextStream(stderr) << "harness: couldn't save " << out << "\n";
        return 1;
    }
    QTextStream(stdout) << out << "\n";
    backend.connection()->stop();
    return 0;
}
