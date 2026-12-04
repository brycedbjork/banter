#pragma once

#include <QColor>
#include <QFileSystemWatcher>
#include <QHash>
#include <QLocalSocket>
#include <QObject>
#include <QProcess>
#include <QTimer>
#include <QVariantMap>

// Follows the Omarchy theme live: its whole palette, whether it is light or
// dark, and Hyprland's window rounding as radius. On top of the template's
// properties, banter's surfaces carry the design's --bt-* names, so QML reads
// theme.bg, theme.side, theme.recv..., each one a colors.toml key (derived
// from the background and foreground when an older theme lacks it).
class Theme : public QObject {
    Q_OBJECT
    Q_PROPERTY(QColor accent READ accent NOTIFY changed)
    Q_PROPERTY(QColor accentForeground READ accentForeground NOTIFY changed)
    Q_PROPERTY(QColor background READ background NOTIFY changed)
    Q_PROPERTY(QColor foreground READ foreground NOTIFY changed)
    Q_PROPERTY(QVariantMap colors READ colors NOTIFY changed)
    Q_PROPERTY(bool light READ light NOTIFY changed)
    Q_PROPERTY(int radius READ radius NOTIFY changed)
    Q_PROPERTY(QColor bg READ bg NOTIFY changed)
    Q_PROPERTY(QColor side READ side NOTIFY changed)
    Q_PROPERTY(QColor deep READ deep NOTIFY changed)
    Q_PROPERTY(QColor raised READ raised NOTIFY changed)
    Q_PROPERTY(QColor recv READ recv NOTIFY changed)
    Q_PROPERTY(QColor line READ line NOTIFY changed)
    Q_PROPERTY(QColor fg READ fg NOTIFY changed)
    Q_PROPERTY(QColor fg2 READ fg2 NOTIFY changed)
    Q_PROPERTY(QColor muted READ muted NOTIFY changed)
    Q_PROPERTY(QColor onAccent READ onAccent NOTIFY changed)
    Q_PROPERTY(QColor selection READ selection NOTIFY changed)
    Q_PROPERTY(QColor green READ green NOTIFY changed)
    Q_PROPERTY(QColor onGreen READ onGreen NOTIFY changed)
    Q_PROPERTY(QColor red READ red NOTIFY changed)
    Q_PROPERTY(QColor blue READ blue NOTIFY changed)
    Q_PROPERTY(QString font READ font CONSTANT)

public:
    // Tests pass a temp directory, a fake hyprctl, and their own event socket.
    explicit Theme(const QString &currentDirectory = {}, QObject *parent = nullptr, const QString &hyprctl = {},
                   const QString &hyprlandEvents = {});
    ~Theme() override;

    QColor accent() const { return color("accent"); }
    QColor accentForeground() const;
    QColor background() const { return color("background"); }
    QColor foreground() const { return color("foreground"); }
    QVariantMap colors() const;
    bool light() const { return m_light; }
    int radius() const { return m_radius; }

    QColor bg() const { return background(); }
    QColor side() const { return color("dark_background"); }
    QColor deep() const { return color("darker_background"); }
    QColor raised() const { return color("lighter_background"); }
    // Received bubbles and hairlines sit one step off the background, which is
    // a darker step on a light theme and a lighter one on a dark theme.
    QColor recv() const { return m_light ? side() : raised(); }
    QColor line() const { return m_light ? deep() : raised(); }
    QColor fg() const { return foreground(); }
    QColor fg2() const { return color("light_foreground"); }
    QColor muted() const { return color("muted"); }
    QColor onAccent() const { return readableOn(accent()); }
    QColor selection() const { return color("selection"); }
    QColor green() const { return color("green"); }
    QColor onGreen() const { return readableOn(green()); }
    QColor red() const { return color("red"); }
    QColor blue() const { return color("blue"); }
    QString font() const;
    // The theme's own ink or paper, whichever reads better on a color, so text
    // on a sent bubble matches the rest rather than pure black or white.
    QColor readableOn(const QColor &color) const;
    static double luminance(const QColor &color);

    struct Palette {
        QHash<QString, QColor> colors;
        bool light = false;
    };
    static Palette readThemeColors(const QString &path);
    QColor color(const QString &key) const;

signals:
    void changed();

private:
    void reload();
    void refreshRounding();

    QString m_directory;
    QHash<QString, QColor> m_colors;
    bool m_light = false;
    QFileSystemWatcher m_watcher;
    QTimer m_debounce;
    QString m_hyprctl;
    int m_radius = 0;
    bool m_roundingAgain = false;
    QProcess m_roundingProcess;
    QTimer m_roundingTimeout;
    QLocalSocket m_events;
    QTimer m_reconnect;
};
