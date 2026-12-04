// banter: iMessage on Omarchy, through a Mac you own.

#include <QCommandLineParser>
#include <QGuiApplication>
#include <QIcon>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QTextStream>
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
    // and the launcher pick up the installed icon.
    app.setDesktopFileName("banter");
    app.setWindowIcon(QIcon::fromTheme("banter"));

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

    // One banter per session: a second launch hands its request to the first.
    if (AppController::callRunning(quickReply ? "QuickReply" : "Activate", parser.value(chatOption)))
        return 0;

    const bool background = parser.isSet(backgroundOption) || quickReply;
    AppController controller(background);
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

    backend.start();
    if (quickReply)
        emit controller.quickReplyRequested(parser.value(chatOption));

    return app.exec();
}
