#pragma once

#include <QObject>
#include <QVariantMap>

// Opens files through xdg-desktop-portal's FileChooser over D-Bus, so the
// picker is the desktop's own and banter never needs QFileDialog.
class PortalPicker : public QObject {
    Q_OBJECT

public:
    explicit PortalPicker(QObject *parent = nullptr) : QObject(parent) {}

    // False when no portal answers; picked() follows once the user chooses.
    bool open(const QString &title);

signals:
    void picked(const QStringList &paths);

private slots:
    void onResponse(uint response, const QVariantMap &results);

private:
    QString m_path;
};
