#include "rowsmodel.h"

RowsModel::RowsModel(const QStringList &roles, QObject *parent) : QAbstractListModel(parent), m_roles(roles) {
    if (!m_roles.contains("key"))
        m_roles.prepend("key");
}

int RowsModel::rowCount(const QModelIndex &parent) const {
    return parent.isValid() ? 0 : int(m_rows.size());
}

QVariant RowsModel::data(const QModelIndex &index, int role) const {
    if (!index.isValid() || index.row() >= m_rows.size())
        return {};
    const int column = role - Qt::UserRole - 1;
    if (column < 0 || column >= m_roles.size())
        return {};
    return m_rows.at(index.row()).value(m_roles.at(column));
}

QHash<int, QByteArray> RowsModel::roleNames() const {
    QHash<int, QByteArray> names;
    for (int i = 0; i < m_roles.size(); ++i)
        names.insert(Qt::UserRole + 1 + i, m_roles.at(i).toUtf8());
    return names;
}

QVariantMap RowsModel::get(int row) const {
    return row >= 0 && row < m_rows.size() ? m_rows.at(row) : QVariantMap();
}

int RowsModel::indexOf(const QString &key) const {
    for (int i = 0; i < m_rows.size(); ++i)
        if (m_rows.at(i).value("key").toString() == key)
            return i;
    return -1;
}

void RowsModel::setRows(const QList<QVariantMap> &rows) {
    const int oldCount = int(m_rows.size()), newCount = int(rows.size());
    auto key = [](const QVariantMap &row) { return row.value("key").toString(); };

    int prefix = 0;
    while (prefix < oldCount && prefix < newCount && key(m_rows.at(prefix)) == key(rows.at(prefix)))
        ++prefix;
    int suffix = 0;
    while (suffix < oldCount - prefix && suffix < newCount - prefix
           && key(m_rows.at(oldCount - 1 - suffix)) == key(rows.at(newCount - 1 - suffix)))
        ++suffix;

    // Rows kept on both ends may still have changed content.
    QList<int> changed;
    for (int i = 0; i < prefix; ++i)
        if (m_rows.at(i) != rows.at(i))
            changed << i;
    for (int i = 0; i < suffix; ++i)
        if (m_rows.at(oldCount - 1 - i) != rows.at(newCount - 1 - i))
            changed << newCount - 1 - i;

    const int removed = oldCount - prefix - suffix, inserted = newCount - prefix - suffix;
    if (removed > 0) {
        beginRemoveRows({}, prefix, prefix + removed - 1);
        m_rows.remove(prefix, removed);
        endRemoveRows();
    }
    if (inserted > 0) {
        beginInsertRows({}, prefix, prefix + inserted - 1);
        for (int i = 0; i < inserted; ++i)
            m_rows.insert(prefix + i, rows.at(prefix + i));
        endInsertRows();
    }
    m_rows = rows;
    for (int row : changed)
        emit dataChanged(index(row), index(row));
    if (oldCount != newCount)
        emit countChanged();
}
