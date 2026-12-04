#pragma once

#include <QHash>
#include <QObject>
#include <QStringList>
#include <QVariantMap>

// Desktop notifications over org.freedesktop.Notifications, which the
// Omarchy shell serves. One notification per chat, replaced as more arrive,
// with actions the Mac can do right now.
class Notifier : public QObject {
    Q_OBJECT

public:
    struct Note {
        QString chat;
        QString guid; // the message
        QString summary;
        QString body;
        QString image; // a local file, or empty
        QStringList actions; // key, label, key, label...
    };

    explicit Notifier(QObject *parent = nullptr);

    void setEnabled(bool enabled) { m_enabled = enabled; }
    bool enabled() const { return m_enabled; }

    void show(const Note &note);
    void dismiss(const QString &chat);
    // What the last show() sent, for tests and for the harness.
    Note last() const { return m_last; }

signals:
    // key is the action's key: default, reply, like, read.
    void actionInvoked(const QString &chat, const QString &guid, const QString &key);

private slots:
    void onActionInvoked(uint id, const QString &key);
    void onClosed(uint id, uint reason);

private:
    bool m_enabled = true;
    bool m_connected = false;
    QHash<QString, uint> m_ids;           // chat -> notification id
    QHash<uint, QPair<QString, QString>> m_targets; // id -> (chat, guid)
    Note m_last;
};
