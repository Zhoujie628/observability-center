/** 日历周期工具：周期键、起止边界、键转日期与详情页窗口边界。
 *
 * 列表页周期看板与详情页指标窗口共用这一份实现（周一锚点、闰年/跨年取值由
 * 这里唯一维护）；此前实现在 views/task-list.jsx，抽出避免两处日历口径漂移。
 */

const pad = (n) => String(n).padStart(2, '0');

/** 周期键：day `YYYY-MM-DD`、week `YYYY-Wnn`、month `YYYY-MM`、quarter `YYYY-Qn`、year `YYYY`。 */
export function periodKeyOf(type, date) {
    const d = new Date(date);
    if (type === 'day') return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
    if (type === 'week') { const onejan = new Date(d.getFullYear(), 0, 1); const week = Math.ceil(((d - onejan) / 86400000 + onejan.getDay() + 1) / 7); return `${d.getFullYear()}-W${pad(week)}`; }
    if (type === 'month') return `${d.getFullYear()}-${pad(d.getMonth() + 1)}`;
    if (type === 'quarter') return `${d.getFullYear()}-Q${Math.floor(d.getMonth() / 3) + 1}`;
    if (type === 'year') return `${d.getFullYear()}`;
    return '';
}

/** 周期起点（本地时区 00:00）；周以周一为锚（getDay() 周日=0 的坑在此统一处理）。 */
export function periodStart(type, date) {
    const d = new Date(date);
    if (type === 'day') return new Date(d.getFullYear(), d.getMonth(), d.getDate());
    if (type === 'week') { const day = d.getDay() || 7; const start = new Date(d); start.setDate(d.getDate() - day + 1); start.setHours(0, 0, 0, 0); return start; }
    if (type === 'month') return new Date(d.getFullYear(), d.getMonth(), 1);
    if (type === 'quarter') return new Date(d.getFullYear(), Math.floor(d.getMonth() / 3) * 3, 1);
    if (type === 'year') return new Date(d.getFullYear(), 0, 1);
    return d;
}

/** 周期终点（下周期起点，排他端）。 */
export function periodEnd(type, date) {
    const d = new Date(date);
    if (type === 'day') return new Date(d.getFullYear(), d.getMonth(), d.getDate() + 1);
    if (type === 'week') { const day = d.getDay() || 7; const start = new Date(d); start.setDate(d.getDate() - day + 1); start.setHours(0, 0, 0, 0); return new Date(start.getFullYear(), start.getMonth(), start.getDate() + 7); }
    if (type === 'month') return new Date(d.getFullYear(), d.getMonth() + 1, 1);
    if (type === 'quarter') return new Date(d.getFullYear(), Math.floor(d.getMonth() / 3) * 3 + 3, 1);
    if (type === 'year') return new Date(d.getFullYear() + 1, 0, 1);
    return d;
}

/** 周期键 → 该周期内任一时刻（用于反查起止边界）。非法键回退当前时刻。 */
export function keyToDate(key, type) {
    if (type === 'day') return new Date(key + 'T00:00:00');
    if (type === 'month') return new Date(key + '-01T00:00:00');
    if (type === 'year') return new Date(key + '-01-01T00:00:00');
    if (type === 'week') { const m = key.match(/^(\d{4})-W(\d{2})$/); if (m) { const onejan = new Date(Number(m[1]), 0, 1); return new Date(Number(m[1]), 0, 1 + (Number(m[2]) - 1) * 7 + (1 - (onejan.getDay() || 7))); } return new Date(); }
    if (type === 'quarter') { const m = key.match(/^(\d{4})-Q(\d)$/); if (m) return new Date(Number(m[1]), (Number(m[2]) - 1) * 3, 1); return new Date(); }
    return new Date();
}

/** 详情页指标窗口边界：周期起点 ~ min(周期终点, now)。
 * 过去周期完整闭合（如上周 = 上周一 00:00 ~ 周日 24:00）；当前周期截到当下。 */
export function periodBounds(type, key) {
    const date = keyToDate(key, type);
    const start = periodStart(type, date);
    const end = periodEnd(type, date);
    return { start, end: end <= new Date() ? end : new Date() };
}
