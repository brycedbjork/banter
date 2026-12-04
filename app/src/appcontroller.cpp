#include "appcontroller.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusInterface>
#include <QDBusReply>

QString AppController::version() const {
    return QCoreApplication::applicationVersion();
}

bool AppController::registerService() {
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return true; // No session bus: nothing else to share with.
    if (!bus.registerService(ServiceName))
        return false;
    bus.registerObject("/", this, QDBusConnection::ExportScriptableSlots);
    return true;
}

bool AppController::callRunning(const QString &method, const QString &argument) {
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected() || !bus.interface()->isServiceRegistered(ServiceName))
        return false;
    QDBusInterface running(ServiceName, "/", ServiceName, bus);
    const QDBusMessage reply = method == "QuickReply" ? running.call(method, argument) : running.call(method);
    return reply.type() != QDBusMessage::ErrorMessage;
}
