// scripts/reports/staff-report.js
// Standalone Staff Overview Report controller — filter bar, custom date popover,
// and UI navigation ready for RPC/KPI/table wiring in the next step.

const MONTHS_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

function toIso(d) {
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

function fmtShortDate(isoStr) {
    if (!isoStr || !/^\d{4}-\d{2}-\d{2}$/.test(isoStr)) return isoStr || '';
    const [y, m, d] = isoStr.split('-');
    return `${d} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
}

export function getDateRange(preset = activeDatePreset) {
    const now   = new Date();
    const today = new Date(now.getFullYear(), now.getMonth(), now.getDate());

    if (preset === '7days') {
        const from = new Date(today);
        from.setDate(today.getDate() - 6);
        return { start: toIso(from), end: toIso(today) };
    }
    if (preset === '30days') {
        const from = new Date(today);
        from.setDate(today.getDate() - 29);
        return { start: toIso(from), end: toIso(today) };
    }
    if (preset === 'custom') {
        const s = appliedCustomStart || document.getElementById('filterStartDate')?.value || '';
        const e = appliedCustomEnd   || document.getElementById('filterEndDate')?.value   || '';
        if (s && e) {
            return s <= e ? { start: s, end: e } : { start: e, end: s };
        }
    }
    return { start: toIso(today), end: toIso(today) };
}

function syncDateInputs(start, end) {
    const s = document.getElementById('filterStartDate');
    const e = document.getElementById('filterEndDate');
    if (s) s.value = start;
    if (e) e.value = end;
}

function setDefaultDates() {
    activeDatePreset = 'today';
    const { start, end } = getDateRange('today');
    syncDateInputs(start, end);
}

function syncDateSelectWidth() {
    const sel = document.getElementById('filterDateRange');
    if (!sel) return;
    const selectedText = sel.options[sel.selectedIndex]?.textContent || '';
    let textWidth = selectedText.length * 7.5 + 8;

    try {
        const style = window.getComputedStyle(sel);
        const canvas = syncDateSelectWidth._canvas || (syncDateSelectWidth._canvas = document.createElement('canvas'));
        const ctx = canvas.getContext?.('2d');
        if (ctx) {
            ctx.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
            textWidth = Math.ceil(ctx.measureText(selectedText).width);
        }
    } catch { /* non-DOM test environment */ }

    sel.style.width = `${textWidth + 34}px`;
}

function syncFilterHighlights() {
    const streamSel  = document.getElementById('filterStream');
    const statusSel  = document.getElementById('filterStatus');
    const streamPill = document.getElementById('filterStreamPill');
    const statusPill = document.getElementById('filterStatusPill');

    if (streamPill && streamSel) {
        streamPill.classList.toggle('active-filter', streamSel.value !== 'all');
    }
    if (statusPill && statusSel) {
        statusPill.classList.toggle('active-filter', statusSel.value !== 'all');
    }
}

export function getSelectedFilters() {
    const range = getDateRange(activeDatePreset);
    return {
        preset: activeDatePreset,
        startDate: range.start,
        endDate: range.end,
        stream: document.getElementById('filterStream')?.value || 'all',
        status: document.getElementById('filterStatus')?.value || 'all'
    };
}

function handleApplyFilters() {
    syncFilterHighlights();
    const filters = getSelectedFilters();
    console.log('[staff-report] Active filters:', filters);
}

function initDateFilterControls() {
    const dateSelect   = document.getElementById('filterDateRange');
    const customOption = document.getElementById('srCustomDateOption');
    const popover      = document.getElementById('srCustomDatePopover');
    const controlGroup = document.getElementById('srDateControlGroup');
    const btnDateIcon  = document.getElementById('srBtnDateIcon');
    const startInput   = document.getElementById('filterStartDate');
    const endInput     = document.getElementById('filterEndDate');
    const applyBtn     = document.getElementById('srCustomDateApply');
    const resetBtn     = document.getElementById('srCustomDateReset');
    const closeBtn     = document.getElementById('srCustomDateClose');

    if (!dateSelect || !popover) return;

    syncDateSelectWidth();
    if (document.fonts && document.fonts.ready) {
        document.fonts.ready.then(syncDateSelectWidth);
    }

    function openPopover() {
        const range = getDateRange(activeDatePreset);
        syncDateInputs(range.start, range.end);
        popover.style.display = 'block';
        if (typeof feather !== 'undefined') feather.replace();
    }

    function closePopover(revert) {
        popover.style.display = 'none';
        if (!revert) return;

        if (activeDatePreset !== 'custom') {
            dateSelect.value = activeDatePreset;
            const range = getDateRange(activeDatePreset);
            syncDateInputs(range.start, range.end);
        } else if (appliedCustomStart && appliedCustomEnd) {
            syncDateInputs(appliedCustomStart, appliedCustomEnd);
        }
        syncDateSelectWidth();
    }

    dateSelect.addEventListener('change', () => {
        if (dateSelect.value === 'custom') {
            syncDateSelectWidth();
            openPopover();
        } else {
            activeDatePreset   = dateSelect.value;
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            if (customOption) customOption.textContent = 'Custom Date Range';
            const range = getDateRange(activeDatePreset);
            syncDateInputs(range.start, range.end);
            syncDateSelectWidth();
            closePopover(false);
            handleApplyFilters();
        }
    });

    if (btnDateIcon) {
        btnDateIcon.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (popover.style.display === 'block') {
                closePopover(true);
            } else {
                openPopover();
            }
        });
    }

    if (applyBtn) {
        applyBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            let s     = startInput?.value?.trim() || '';
            let eDate = endInput?.value?.trim()   || '';
            if (!s || !eDate) {
                alert('Please select both From and To dates.');
                return;
            }
            if (s > eDate) {
                [s, eDate] = [eDate, s];
            }
            activeDatePreset   = 'custom';
            appliedCustomStart = s;
            appliedCustomEnd   = eDate;
            syncDateInputs(s, eDate);

            dateSelect.value = 'custom';
            if (customOption) {
                customOption.textContent = `${fmtShortDate(s)} → ${fmtShortDate(eDate)}`;
            }
            syncDateSelectWidth();
            closePopover(false);
            handleApplyFilters();
        });
    }

    if (resetBtn) {
        resetBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            activeDatePreset   = 'today';
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            dateSelect.value   = 'today';
            if (customOption) customOption.textContent = 'Custom Date Range';
            const range = getDateRange('today');
            syncDateInputs(range.start, range.end);
            syncDateSelectWidth();
            closePopover(false);
            handleApplyFilters();
        });
    }

    if (closeBtn) {
        closeBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            closePopover(true);
        });
    }

    if (!document.__staffReportPopoverOutsideClickBound) {
        document.__staffReportPopoverOutsideClickBound = true;
        document.addEventListener('click', (e) => {
            const p = document.getElementById('srCustomDatePopover');
            const g = document.getElementById('srDateControlGroup');
            if (p && p.style.display === 'block' && g && !g.contains(e.target)) {
                closePopover(true);
            }
        });
    }
}

export function initStaffReportPage() {
    setDefaultDates();
    initDateFilterControls();
    syncFilterHighlights();

    const btnApply = document.getElementById('btnApplyFilters');
    if (btnApply) btnApply.onclick = handleApplyFilters;

    ['filterStream', 'filterStatus'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = syncFilterHighlights;
    });

    const btnPrint = document.getElementById('btnPrint');
    if (btnPrint) btnPrint.onclick = () => window.print();
}

if (typeof document !== 'undefined') {
    document.addEventListener('DOMContentLoaded', initStaffReportPage);
}
