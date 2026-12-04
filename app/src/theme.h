#pragma once

#include <QColor>
#include <QFileSystemWatcher>
#include <QHash>
#include <QObject>
#include <QProcess>
#include <QTimer>

// Follows the Omarchy theme live: every color banter draws with comes from the
// theme's colors.toml, and corners follow Hyprland's rounding. The names match
// the design's --bt-* tokens, so QML reads theme.bg, theme.side, theme.recv...
class Theme : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool dark READ dark NOTIFY changed)
    Q_PROPERTY(QColor bg READ bg NOTIFY changed)
    Q_PROPERTY(QColor side READ side NOTIFY changed)
    Q_PROPERTY(QColor deep READ deep NOTIFY changed)
    Q_PROPERTY(QColor raised READ raised NOTIFY changed)
    Q_PROPERTY(QColor recv READ recv NOTIFY changed)
    Q_PROPERTY(QColor line READ line NOTIFY changed)
    Q_PROPERTY(QColor fg READ fg NOTIFY changed)
    Q_PROPERTY(QColor fg2 READ fg2 NOTIFY changed)
    Q_PROPERTY(QColor muted READ muted NOTIFY changed)
    Q_PROPERTY(QColor accent READ accent NOTIFY changed)
    Q_PROPERTY(QColor onAccent READ onAccent NOTIFY changed)
    Q_PROPERTY(QColor selection READ selection NOTIFY changed)
    Q_PROPERTY(QColor green READ green NOTIFY changed)
    Q_PROPERTY(QColor onGreen READ onGreen NOTIFY changed)
    Q_PROPERTY(QColor red READ red NOTIFY changed)
    Q_PROPERTY(QColor blue READ blue NOTIFY changed)
    Q_PROPERTY(QString accentForeground READ accentForeground NOTIFY changed)
    Q_PROPERTY(int radius READ radius NOTIFY changed)
    Q_PROPERTY(QString font READ font CONSTANT)

public:
    explicit Theme(const QString &currentDirectory = {}, QObject *parent = nullptr, const QString &hyprctl = {});
    ~Theme() override;

    bool dark() const { return m_dark; }
    QColor bg() const { return color("background"); }
    QColor side() const { return color("dark_background"); }
    QColor deep() const { return color("darker_background"); }
    QColor raised() const { return color("lighter_background"); }
    // Received bubbles and hairlines sit one step off the background, which is
    // a darker step on a light theme and a lighter one on a dark theme.
    QColor recv() const { return m_dark ? raised() : side(); }
    QColor line() const { return m_dark ? raised() : deep(); }
    QColor fg() const { return color("foreground"); }
    QColor fg2() const { return color("light_foreground"); }
    QColor muted() const { return color("muted"); }
    QColor accent() const { return color("accent"); }
    QColor onAccent() const { return readableOn(accent()); }
    QColor selection() const { return color("selection"); }
    QColor green() const { return color("green"); }
    QColor onGreen() const { return readableOn(green()); }
    QColor red() const { return color("red"); }
    QColor blue() const { return color("blue"); }
    QString accentForeground() const { return onAccent().name(); }
    int radius() const { return m_radius; }
    QString font() const;

    QColor color(const QString &key) const { return m_colors.value(key); }
    QString directory() const { return m_directory; }

    static QHash<QString, QColor> readColors(const QString &path);
    static QHash<QString, QColor> fallbackColors();
    // The theme's foreground or background, whichever reads better on a color.
    QColor readableOn(const QColor &color) const;
    static double luminance(const QColor &color);

signals:
    void changed();

private:
    void reload();
    void refreshRounding();

    QString m_directory;
    QHash<QString, QColor> m_colors;
    bool m_dark = true;
    QFileSystemWatcher m_watcher;
    QTimer m_debounce;
    QString m_hyprctl;
    int m_radius = 0;
    QProcess m_roundingProcess;
    QTimer m_roundingPoll, m_roundingTimeout;
};
