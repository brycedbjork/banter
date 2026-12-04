// banter: iMessage on Omarchy, through a Mac you own.

#include <QCommandLineParser>
#include <QGuiApplication>
#include <QIcon>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QKeySequence>
#include <QQuickWindow>
#include <QTextStream>
#include <QTimer>
#include <QUrl>

#include "appcontroller.h"
#include "backend.h"
#include "config.h"
#include "theme.h"
#include "translator.h"

int main(int argc, char *argv[]) {
    QGuiApplication app(argc, argv);
    app.setApplicationName("banter");
    app.setApplicationVersion(BANTER_VERSION);

    // Matches the window to banter.desktop, so the compositor (Wayland app_id)
    // and the launcher pick up the installed icon. The compiled-in copy covers
    // a run from build/, and needs qt6-svg's icon engine.
    app.setDesktopFileName("banter");
    app.setWindowIcon(QIcon::fromTheme("banter", QIcon(":/banter.svg")));

    QCommandLineParser parser;
    parser.setApplicationDescription("iMessage on Omarchy, through a Mac you own.");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addPositionalArgument("command", "open (the default), or quick-reply.", "[open|quick-reply]");
    QCommandLineOption chatOption("chat", "With quick-reply: the chat to answer (its guid).", "guid");
    QCommandLineOption hostOption("host", "Connect to this Mac instead of the configured one.", "host");
    QCommandLineOption backgroundOption("background", "Start without a window, for notifications.");
    parser.addOptions({chatOption, hostOption, backgroundOption});
    parser.process(app);

    const QString command = parser.positionalArguments().value(0, "open");
    if (command != "open" && command != "quick-reply") {
        QTextStream(stderr) << "banter: unknown command " << command << "\n";
        return 1;
    }
    const bool quickReply = command == "quick-reply";

    // `omarchy agent look app` runs banter offscreen to draw it: never hand
    // that to a running banter, or claim its D-Bus name.
    const QString lookShot = qEnvironmentVariable("OMARCHY_LOOK_SCREENSHOT");

    // One banter per session: a second launch hands its request to the first.
    if (lookShot.isEmpty() && AppController::callRunning(quickReply ? "QuickReply" : "Activate", parser.value(chatOption)))
        return 0;

    const bool background = parser.isSet(backgroundOption) || quickReply;
    AppController controller(background);
    if (lookShot.isEmpty())
        controller.registerService();

    QQuickStyle::setStyle("Material");

    // Installed before anything is translated, and every qsTr() binding is
    // re-evaluated when the Omarchy language changes.
    Translator translator;
    app.installTranslator(&translator);

    Config config = Config::load();
    if (parser.isSet(hostOption))
        config.host = parser.value(hostOption);

    Theme theme;
    Backend backend(config);

    QQmlApplicationEngine engine;
    QObject::connect(&translator, &Translator::changed, &engine, &QQmlEngine::retranslate);
    engine.rootContext()->setContextProperty("translator", &translator);
    engine.rootContext()->setContextProperty("theme", &theme);
    engine.rootContext()->setContextProperty("backend", &backend);
    engine.rootContext()->setContextProperty("app", &controller);
    engine.load(QUrl("qrc:/Main.qml"));
    if (engine.rootObjects().isEmpty())
        return 1;

    // A first run waits for the first-run window's Connect.
    if (!backend.askToConnect())
        backend.start();
    if (quickReply)
        emit controller.quickReplyRequested(parser.value(chatOption));

    // `omarchy agent look app` runs the app offscreen with these set, to see
    // the window without a display: size it to OMARCHY_LOOK_SIZE when given,
    // press the keys in OMARCHY_LOOK_KEYS through the window's Shortcuts,
    // save it once it has settled, and quit.
    if (!lookShot.isEmpty()) {
        const QStringList size = qEnvironmentVariable("OMARCHY_LOOK_SIZE").split('x');
        if (auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst()); window && size.size() == 2)
            window->resize(size[0].toInt(), size[1].toInt());
        const QStringList keys = qEnvironmentVariable("OMARCHY_LOOK_KEYS").split(' ', Qt::SkipEmptyParts);
        for (int i = 0; i < keys.size(); ++i) {
            QTimer::singleShot(800 + i * 300, &app, [&engine, key = QKeySequence(keys[i])] {
                for (QObject *shortcut : engine.rootObjects().constFirst()->findChildren<QObject *>()) {
                    if (qstrcmp(shortcut->metaObject()->className(), "QQuickShortcut") == 0
                        && shortcut->property("enabled").toBool()
                        && QKeySequence(shortcut->property("sequence").toString()) == key) {
                        QMetaObject::invokeMethod(shortcut, "activated");
                        break;
                    }
                }
            });
        }
        const int delay = qEnvironmentVariableIsSet("OMARCHY_LOOK_DELAY_MS") ? qEnvironmentVariableIntValue("OMARCHY_LOOK_DELAY_MS") : 1500;
        QTimer::singleShot(800 + keys.size() * 300 + delay, &app, [&engine, lookShot] {
            if (auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst()))
                window->grabWindow().save(lookShot);
            QCoreApplication::quit();
        });
    }

    return app.exec();
}
