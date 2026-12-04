#pragma once

#include <QObject>
#include <QString>

// What the window needs from the process around it, handed to QML as `app`:
// whether banter runs in the background (closing hides the window, so
// notifications keep coming), and requests from other `banter` invocations
// over D-Bus, such as `banter quick-reply` from a Hyprland binding.
class AppController : public QObject {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "io.github.brycedbjork.banter")
    Q_PROPERTY(bool background READ background CONSTANT)
    Q_PROPERTY(QString version READ version CONSTANT)

public:
    static constexpr const char *ServiceName = "io.github.brycedbjork.banter";

    explicit AppController(bool background, QObject *parent = nullptr) : QObject(parent), m_background(background) {}

    bool background() const { return m_background; }
    QString version() const;

    // Registers on the session bus; false when another banter already has.
    bool registerService();
    // Asks a running banter to do something; false when none is running.
    static bool callRunning(const QString &method, const QString &argument = {});

public slots:
    Q_SCRIPTABLE void Activate() { emit activateRequested(); }
    Q_SCRIPTABLE void QuickReply(const QString &chat) { emit quickReplyRequested(chat); }

signals:
    void activateRequested();
    void quickReplyRequested(const QString &chat);

private:
    bool m_background;
};
