#pragma once

#include <QElapsedTimer>
#include <QHash>
#include <QJsonObject>
#include <QJsonValue>
#include <QObject>
#include <QProcess>
#include <QStringList>
#include <QTimer>
#include <functional>

// An error from banterd, or from the pipe to it. kind is the protocol's
// error.data.kind, or "disconnected" and "timeout" for the pipe's own.
struct RpcError {
    QString kind;
    QString message;
    QJsonObject data;
    bool isNull() const { return kind.isEmpty(); }
};

// One `ssh ... banterd serve` process at a time, speaking newline-delimited
// JSON-RPC 2.0 over its stdin and stdout (docs/protocol.md). It says hello on
// every start and reconnects with the protocol's backoff when the process
// ends; what to do once connected (subscribe, resync) is the Backend's.
class Connection : public QObject {
    Q_OBJECT

public:
    enum State { Stopped, Connecting, Open, Waiting };
    Q_ENUM(State)
    using Callback = std::function<void(const QJsonValue &result, const RpcError &error)>;

    explicit Connection(const QStringList &argv, QObject *parent = nullptr);
    ~Connection() override;

    void setArgv(const QStringList &argv) { m_argv = argv; }
    QStringList argv() const { return m_argv; }

    void start();
    void stop();
    // Skips the rest of the backoff and tries now.
    void retryNow();

    State state() const { return m_state; }
    bool isOpen() const { return m_state == Open; }
    QJsonObject hello() const { return m_hello; }
    QString lastError() const { return m_lastError; }
    int retryIn() const;
    int helloMilliseconds() const { return m_helloMs; }
    int attempts() const { return m_attempt; }

    // Returns the request id, or -1 when not open (the callback then runs
    // with "disconnected" before this returns).
    int request(const QString &method, const QJsonObject &params, Callback callback = {}, int timeoutMs = 30000);

    // 1, 2, 4, 8, 16, 30 s, then every 30 s.
    static int backoffSeconds(int attempt);

    // Splits a byte stream into complete lines; partial ones stay in buffer.
    static QList<QByteArray> takeLines(QByteArray &buffer);

signals:
    void stateChanged();
    void opened(const QJsonObject &hello);
    void closed();
    void notification(const QString &method, const QJsonObject &params);
    void lastErrorChanged();
    void stderrLine(const QString &line);

private:
    void launch();
    void handleLine(const QByteArray &line);
    void processEnded(const QString &reason);
    void setState(State state);
    void setLastError(const QString &error);
    void failAll(const RpcError &error);
    int send(const QString &method, const QJsonObject &params, Callback callback, int timeoutMs);

    struct Pending {
        Callback callback;
        QTimer *timer = nullptr;
    };

    QStringList m_argv;
    QProcess *m_process = nullptr;
    QByteArray m_stdout, m_stderr;
    QString m_lastStderr;
    QString m_helloError;
    QHash<int, Pending> m_pending;
    int m_nextId = 1;
    State m_state = Stopped;
    QJsonObject m_hello;
    QString m_lastError;
    int m_attempt = 0;
    QTimer m_retry;
    QElapsedTimer m_retryClock;
    QElapsedTimer m_helloClock;
    int m_helloMs = 0;
};
