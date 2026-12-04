#include "notifier.h"

#include <QDBusConnection>
#include <QDBusInterface>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QUrl>

namespace {
const char *Service = "org.freedesktop.Notifications";
const char *Path = "/org/freedesktop/Notifications";
} // namespace

Notifier::Notifier(QObject *parent) : QObject(parent) {
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    m_connected = bus.connect(Service, Path, Service, "ActionInvoked", this, SLOT(onActionInvoked(uint, QString)))
        && bus.connect(Service, Path, Service, "NotificationClosed", this, SLOT(onClosed(uint, uint)));
}

void Notifier::show(const Note &note) {
    m_last = note;
    if (!m_enabled)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    QVariantMap hints{{"desktop-entry", "banter"}, {"category", "im.received"}, {"urgency", QVariant::fromValue<uchar>(1)}};
    if (!note.image.isEmpty())
        hints["image-path"] = QUrl::fromLocalFile(note.image).toString();
    QDBusInterface notifications(Service, Path, Service, bus);
    const uint replaces = m_ids.value(note.chat, 0);
    QDBusPendingCall call = notifications.asyncCall("Notify", QStringLiteral("banter"), replaces,
                                                    QStringLiteral("banter"), note.summary, note.body, note.actions,
                                                    hints, -1);
    auto *watcher = new QDBusPendingCallWatcher(call, this);
    const QString chat = note.chat, guid = note.guid;
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, chat, guid](QDBusPendingCallWatcher *w) {
        QDBusPendingReply<uint> reply = *w;
        w->deleteLater();
        if (reply.isError())
            return;
        const uint id = reply.value();
        m_ids.insert(chat, id);
        m_targets.insert(id, {chat, guid});
    });
}

void Notifier::dismiss(const QString &chat) {
    const uint id = m_ids.take(chat);
    if (!id)
        return;
    m_targets.remove(id);
    QDBusInterface notifications(Service, Path, Service, QDBusConnection::sessionBus());
    notifications.asyncCall("CloseNotification", id);
}

void Notifier::onActionInvoked(uint id, const QString &key) {
    if (!m_targets.contains(id))
        return;
    const auto target = m_targets.value(id);
    emit actionInvoked(target.first, target.second, key);
}

void Notifier::onClosed(uint id, uint) {
    const auto target = m_targets.take(id);
    if (!target.first.isEmpty() && m_ids.value(target.first) == id)
        m_ids.remove(target.first);
}
