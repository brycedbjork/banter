#include "connection.h"

#include <QCoreApplication>
#include <QJsonDocument>

Connection::Connection(const QStringList &argv, QObject *parent) : QObject(parent), m_argv(argv) {
    m_retry.setSingleShot(true);
    connect(&m_retry, &QTimer::timeout, this, &Connection::launch);
}

Connection::~Connection() {
    stop();
}

int Connection::backoffSeconds(int attempt) {
    static const int steps[] = {1, 2, 4, 8, 16, 30};
    return attempt < 0 ? 1 : attempt < 6 ? steps[attempt] : 30;
}

QList<QByteArray> Connection::takeLines(QByteArray &buffer) {
    QList<QByteArray> lines;
    qsizetype start = 0;
    for (qsizetype newline = buffer.indexOf('\n'); newline >= 0; newline = buffer.indexOf('\n', start)) {
        QByteArray line = buffer.mid(start, newline - start);
        if (line.endsWith('\r'))
            line.chop(1);
        if (!line.trimmed().isEmpty())
            lines << line;
        start = newline + 1;
    }
    buffer.remove(0, start);
    return lines;
}

void Connection::start() {
    if (m_state == Connecting || m_state == Open)
        return;
    m_attempt = 0;
    launch();
}

void Connection::stop() {
    m_retry.stop();
    if (m_process) {
        QProcess *process = m_process;
        m_process = nullptr;
        process->disconnect(this);
        // banterd exits when its stdin closes; ssh needs a nudge if the
        // network is gone.
        process->closeWriteChannel();
        if (!process->waitForFinished(500)) {
            process->kill();
            process->waitForFinished(500);
        }
        process->deleteLater();
    }
    failAll({"disconnected", tr("Disconnected"), {}});
    setState(Stopped);
}

void Connection::retryNow() {
    if (m_state == Open || m_state == Connecting)
        return;
    m_retry.stop();
    launch();
}

int Connection::retryIn() const {
    if (m_state != Waiting || !m_retry.isActive())
        return 0;
    return qMax(0, int((m_retry.remainingTime() + 999) / 1000));
}

void Connection::launch() {
    if (m_process)
        return;
    if (m_argv.isEmpty()) {
        setLastError(tr("No command to connect with"));
        setState(Stopped);
        return;
    }
    m_stdout.clear();
    m_stderr.clear();
    m_lastStderr.clear();
    m_helloError.clear();
    m_hello = {};
    setState(Connecting);

    m_process = new QProcess(this);
    QProcess *process = m_process;
    process->setProgram(m_argv.first());
    process->setArguments(m_argv.mid(1));
    connect(process, &QProcess::readyReadStandardOutput, this, [this, process] {
        if (process != m_process)
            return;
        m_stdout += process->readAllStandardOutput();
        for (const QByteArray &line : takeLines(m_stdout))
            handleLine(line);
    });
    connect(process, &QProcess::readyReadStandardError, this, [this, process] {
        if (process != m_process)
            return;
        m_stderr += process->readAllStandardError();
        // stderr is diagnostics only: kept for the offline banner, never parsed.
        for (const QByteArray &line : takeLines(m_stderr)) {
            m_lastStderr = QString::fromUtf8(line).trimmed();
            emit stderrLine(m_lastStderr);
        }
    });
    connect(process, &QProcess::errorOccurred, this, [this, process](QProcess::ProcessError error) {
        if (process != m_process || error != QProcess::FailedToStart)
            return;
        processEnded(tr("Couldn't start %1: %2").arg(m_argv.first(), process->errorString()));
    });
    connect(process, &QProcess::finished, this, [this, process](int code, QProcess::ExitStatus status) {
        if (process != m_process)
            return;
        // Whatever was buffered is still worth reading.
        m_stdout += process->readAllStandardOutput();
        for (const QByteArray &line : takeLines(m_stdout))
            handleLine(line);
        m_stderr += process->readAllStandardError();
        if (!m_stderr.trimmed().isEmpty())
            m_lastStderr = QString::fromUtf8(m_stderr).trimmed().split('\n').last().trimmed();
        QString reason = m_lastStderr;
        if (reason.isEmpty())
            reason = status == QProcess::CrashExit ? tr("the connection crashed")
                                                   : tr("the connection closed (exit %1)").arg(code);
        processEnded(reason);
    });

    m_helloClock.start();
    process->start(QIODevice::ReadWrite);

    send("hello", {{"protocol", 1}, {"client", "banter/" + QCoreApplication::applicationVersion()}},
         [this](const QJsonValue &result, const RpcError &error) {
             if (!error.isNull()) {
                 if (error.kind == "disconnected")
                     return;
                 QString message = error.kind == "bad_request" && error.data.contains("supported")
                     ? tr("banterd speaks a different protocol version")
                     : error.message.isEmpty() ? error.kind : error.message;
                 m_helloError = message;
                 setLastError(message);
                 if (m_process)
                     m_process->kill();
                 return;
             }
             m_helloMs = int(m_helloClock.elapsed());
             m_hello = result.toObject();
             m_attempt = 0;
             setLastError({});
             setState(Open);
             emit opened(m_hello);
         },
         20000);
}

void Connection::processEnded(const QString &ended) {
    const QString reason = m_helloError.isEmpty() ? ended : m_helloError;
    QProcess *process = m_process;
    m_process = nullptr;
    if (process)
        process->deleteLater();
    const bool wasOpen = m_state == Open;
    setLastError(reason);
    failAll({"disconnected", reason, {}});
    if (wasOpen)
        emit closed();
    // A server that was up resets the ladder in hello; one that never answered
    // climbs it.
    const int delay = backoffSeconds(m_attempt++);
    m_retry.start(delay * 1000);
    setState(Waiting);
}

void Connection::handleLine(const QByteArray &line) {
    QJsonParseError parseError;
    const QJsonDocument document = QJsonDocument::fromJson(line, &parseError);
    if (parseError.error != QJsonParseError::NoError || !document.isObject()) {
        qWarning("banter: ignoring a line that isn't JSON (%d bytes)", int(line.size()));
        return;
    }
    const QJsonObject object = document.object();
    if (object.contains("id") && !object.value("id").isNull() && !object.contains("method")) {
        const int id = object.value("id").toInt(-1);
        auto it = m_pending.find(id);
        if (it == m_pending.end())
            return;
        Pending pending = it.value();
        m_pending.erase(it);
        if (pending.timer) {
            pending.timer->stop();
            pending.timer->deleteLater();
        }
        RpcError error;
        if (object.contains("error")) {
            const QJsonObject e = object.value("error").toObject();
            error.data = e.value("data").toObject();
            error.kind = error.data.value("kind").toString();
            if (error.kind.isEmpty())
                error.kind = e.value("code").toInt() == -32602 ? "bad_request" : "internal";
            error.message = e.value("message").toString();
        }
        if (pending.callback)
            pending.callback(object.value("result"), error);
        return;
    }
    const QString method = object.value("method").toString();
    if (!method.isEmpty())
        emit notification(method, object.value("params").toObject());
}

int Connection::request(const QString &method, const QJsonObject &params, Callback callback, int timeoutMs) {
    if (m_state != Open) {
        if (callback)
            callback({}, {"disconnected", m_lastError.isEmpty() ? tr("Not connected") : m_lastError, {}});
        return -1;
    }
    return send(method, params, std::move(callback), timeoutMs);
}

int Connection::send(const QString &method, const QJsonObject &params, Callback callback, int timeoutMs) {
    const int id = m_nextId++;
    Pending pending;
    pending.callback = std::move(callback);
    if (timeoutMs > 0) {
        pending.timer = new QTimer(this);
        pending.timer->setSingleShot(true);
        connect(pending.timer, &QTimer::timeout, this, [this, id] {
            auto it = m_pending.find(id);
            if (it == m_pending.end())
                return;
            Pending timedOut = it.value();
            m_pending.erase(it);
            timedOut.timer->deleteLater();
            if (timedOut.callback)
                timedOut.callback({}, {"timeout", tr("banterd didn't answer in time"), {}});
        });
        pending.timer->start(timeoutMs);
    }
    m_pending.insert(id, pending);
    const QJsonObject message{{"jsonrpc", "2.0"}, {"id", id}, {"method", method}, {"params", params}};
    if (m_process)
        m_process->write(QJsonDocument(message).toJson(QJsonDocument::Compact) + '\n');
    return id;
}

void Connection::failAll(const RpcError &error) {
    const auto pending = m_pending;
    m_pending.clear();
    for (const Pending &p : pending) {
        if (p.timer) {
            p.timer->stop();
            p.timer->deleteLater();
        }
        if (p.callback)
            p.callback({}, error);
    }
}

void Connection::setState(State state) {
    if (state == m_state)
        return;
    m_state = state;
    emit stateChanged();
}

void Connection::setLastError(const QString &error) {
    if (error == m_lastError)
        return;
    m_lastError = error;
    emit lastErrorChanged();
}
