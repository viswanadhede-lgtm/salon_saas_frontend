// billing-modal-invoice.js — Modal 6: View Invoice/Receipt, Print-to-PDF Download, & History Export
// Part of scripts/billing/ modularization of billing-subscription.js

'use strict';

import { state } from './billing-state.js';
import { fmtCurrency, formatBillingAddress, showToast, escapeHtml } from './billing-helpers.js';
import { openModal, closeModal } from './billing-renders.js';

let dom = {};
let _activeDocumentItem = null;

export function initModalInvoice(domRefs) {
    dom = domRefs;
}

function computeInvoiceBreakdown(item) {
    let items = Array.isArray(item.items) ? item.items : [];
    let subtotal = 0;

    if (items.length > 0) {
        subtotal = items.reduce((acc, cur) => acc + Number(cur.amount || 0), 0);
    } else {
        subtotal = Math.round(Number(item.amount || 0) / 1.18);
        items = [{
            name: `${item.description || 'Subscription'}`,
            subtitle: item.subtitle || 'Salon software billing',
            amount: subtotal
        }];
    }

    let taxLabel = 'Taxes';
    let gst = 0;
    let total = Number(item.amount ?? subtotal);

    if (!item.taxIncluded) {
        const taxRateFraction = (state.taxSettings?.isActive && Number(state.taxSettings?.taxRate) > 0)
            ? Number(state.taxSettings.taxRate) / 100
            : 0.18;
        taxLabel = (state.taxSettings?.isActive && Number(state.taxSettings?.taxRate) > 0)
            ? `${state.taxSettings.taxName || 'GST'} (${state.taxSettings.taxRate}%)`
            : 'GST (18%)';
        gst = Math.round(subtotal * taxRateFraction);
        total = subtotal + gst;
    } else {
        gst = Math.max(0, total - subtotal);
    }

    return { items, subtotal, taxLabel, gst, total };
}

// ── Invoice / Receipt Modal ────────────────────────────────────

export function openInvoiceModal(invoiceId) {
    const item = state.paymentHistory.find(h => h.id === invoiceId) || state.paymentHistory[0];
    if (!item) return;
    _activeDocumentItem = item;

    const docType = item.documentType || 'Invoice';
    if (dom.invoiceModalTitle) {
        dom.invoiceModalTitle.textContent = `${docType} #${item.id}`;
    }

    const normBadgeStatus = String(item.status || '').toLowerCase();
    let statusBadgeClass = 'is-paid';
    if (normBadgeStatus === 'pending' || normBadgeStatus === 'authorized' || normBadgeStatus === 'created') statusBadgeClass = 'is-pending';
    else if (normBadgeStatus === 'failed' || normBadgeStatus === 'expired') statusBadgeClass = 'is-failed';
    else if (normBadgeStatus === 'refunded' || normBadgeStatus === 'partially refunded') statusBadgeClass = 'is-refunded';

    const statusBadge = document.getElementById('invoiceModalStatusBadge');
    if (statusBadge) {
        statusBadge.className = `invoice-status-badge ${statusBadgeClass}`;
        statusBadge.textContent = String(item.status || 'PAID').toUpperCase();
    }

    const btnRzpReceipt = document.getElementById('btnViewRazorpayInvoice');
    if (btnRzpReceipt) {
        if (item.invoiceUrl && /^https?:\/\//i.test(item.invoiceUrl)) {
            btnRzpReceipt.href = item.invoiceUrl;
            btnRzpReceipt.style.display = 'inline-flex';
        } else {
            btnRzpReceipt.href = '#';
            btnRzpReceipt.style.display = 'none';
        }
    }

    if (dom.btnDownloadInvoicePdf) {
        const span = dom.btnDownloadInvoicePdf.querySelector('span');
        if (span) span.textContent = docType === 'Receipt' ? 'Download Receipt' : 'Download Invoice';
    }

    const { items, subtotal, taxLabel, gst, total } = computeInvoiceBreakdown(item);
    const itemsRowsHtml = items.map(line => `
        <tr>
            <td class="invoice-item-desc">
                <div class="invoice-item-header-row">
                    <span class="invoice-item-name">${escapeHtml(line.name)}</span>
                    ${line.isAddon ? '<span class="invoice-addon-tag">Add-on</span>' : ''}
                </div>
                ${line.subtitle ? `<div class="invoice-item-sub">${escapeHtml(line.subtitle)}</div>` : ''}
            </td>
            <td class="invoice-item-amount">${fmtCurrency(line.amount)}</td>
        </tr>
    `).join('');

    const periodLabel = item.isAddonPurchase ? 'Pass Validity:' : 'Billing Period:';
    const periodRowHtml = item.billingPeriod
        ? `
            <div class="invoice-meta-row">
                <span class="invoice-meta-label">${periodLabel}</span>
                <span class="invoice-meta-value">${escapeHtml(item.billingPeriod)}</span>
            </div>
        `
        : '';

    const billToName = state.billingInfo.legalName || '—';
    const billToAddress = formatBillingAddress(state.billingInfo) || '—';
    const billToMetaParts = [];
    if (state.billingInfo.gstin) billToMetaParts.push(`<span>GSTIN: <strong>${escapeHtml(state.billingInfo.gstin)}</strong></span>`);
    if (state.billingInfo.pan) billToMetaParts.push(`<span>PAN: <strong>${escapeHtml(state.billingInfo.pan)}</strong></span>`);
    if (state.billingInfo.email) billToMetaParts.push(`<span>Email: <strong>${escapeHtml(state.billingInfo.email)}</strong></span>`);
    if (state.billingInfo.phone) billToMetaParts.push(`<span>Phone: <strong>${escapeHtml(state.billingInfo.phone)}</strong></span>`);
    const billToMetaHtml = billToMetaParts.length > 0
        ? `<div class="invoice-customer-meta-row">${billToMetaParts.join('')}</div>`
        : '';

    const totalLabel = normBadgeStatus === 'refunded' ? 'TOTAL REFUNDED' : 'TOTAL PAID';

    dom.invoiceModalBody.innerHTML = `
        <!-- Top Section: Issuer Details (Left) & Transaction Meta (Right) -->
        <div class="invoice-header-grid">
            <div class="invoice-issuer-block">
                <p class="invoice-company-name">BharathBots Technologies</p>
                <p class="invoice-meta-text">Machilipatnam, Andhra Pradesh, India</p>
                <p class="invoice-meta-text">support@bharathbots.com</p>
            </div>
            <div class="invoice-meta-block">
                <div class="invoice-meta-row">
                    <span class="invoice-meta-label">Date:</span>
                    <span class="invoice-meta-value">${escapeHtml(item.date)}</span>
                </div>
                ${periodRowHtml}
                <div class="invoice-meta-row">
                    <span class="invoice-meta-label">Payment Method:</span>
                    <span class="invoice-meta-value">${escapeHtml(item.method)}</span>
                </div>
                <div class="invoice-meta-row">
                    <span class="invoice-meta-label">Payment Ref:</span>
                    <span class="invoice-meta-value invoice-meta-value--mono">${escapeHtml(item.paymentRef || '—')}</span>
                </div>
                <div class="invoice-meta-row">
                    <span class="invoice-meta-label">Status:</span>
                    <span class="invoice-status-pill ${statusBadgeClass}">${escapeHtml(String(item.status || 'PAID').toUpperCase())}</span>
                </div>
            </div>
        </div>

        <div class="invoice-divider"></div>

        <!-- Middle Section: BILL TO Customer Block -->
        <div class="invoice-bill-to-card">
            <div class="invoice-bill-to-header">
                <span class="invoice-bill-to-label">BILL TO</span>
            </div>
            <p class="invoice-customer-name">${escapeHtml(billToName)}</p>
            <p class="invoice-customer-detail">${escapeHtml(billToAddress)}</p>
            ${billToMetaHtml}
        </div>

        <div class="invoice-divider"></div>

        <!-- Items Table -->
        <div class="invoice-table-wrap">
            <table class="invoice-preview-table">
                <thead>
                    <tr>
                        <th class="col-desc">DESCRIPTION</th>
                        <th class="col-amt">AMOUNT</th>
                    </tr>
                </thead>
                <tbody>
                    ${itemsRowsHtml}
                </tbody>
            </table>
        </div>

        <!-- Financial Summary Breakdown -->
        <div class="invoice-summary-section">
            <div class="invoice-summary-spacer"></div>
            <div class="invoice-summary-box">
                <div class="invoice-summary-row">
                    <span class="summary-label">Subtotal</span>
                    <span class="summary-val">${fmtCurrency(subtotal)}</span>
                </div>
                <div class="invoice-summary-row">
                    <span class="summary-label">${escapeHtml(taxLabel)}</span>
                    <span class="summary-val">${fmtCurrency(gst)}</span>
                </div>
                <div class="invoice-summary-divider"></div>
                <div class="invoice-summary-row invoice-summary-row--total">
                    <span class="summary-label-total">${totalLabel}</span>
                    <span class="summary-val-total">${fmtCurrency(total)}</span>
                </div>
            </div>
        </div>

        <!-- Footer Reference Note -->
        <div class="invoice-reference-footer">
            <i data-feather="check-circle" style="width: 14px; height: 14px; stroke: #10b981; flex-shrink: 0;"></i>
            <span>Payment ${normBadgeStatus === 'refunded' ? 'refunded' : 'received'} via <strong>${escapeHtml(item.method)}</strong> &bull; Ref: <code class="invoice-code">${escapeHtml(item.paymentRef || '—')}</code></span>
        </div>
    `;

    if (window.feather) feather.replace();
    openModal(dom.modalViewInvoice);
}

// ── Printable PDF Generator ────────────────────────────────────

function printOrDownloadActiveInvoice() {
    const item = _activeDocumentItem || state.paymentHistory[0];
    if (!item) {
        showToast('No invoice details available to download.', 'error');
        return;
    }

    const docType = item.documentType || 'Invoice';
    const { items, subtotal, taxLabel, gst, total } = computeInvoiceBreakdown(item);
    const normStatus = String(item.status || 'PAID').toUpperCase();
    const totalLabel = normStatus === 'REFUNDED' ? 'TOTAL REFUNDED' : 'TOTAL PAID';

    const billToName = state.billingInfo.legalName || '—';
    const billToAddress = formatBillingAddress(state.billingInfo) || '—';
    const metaDetails = [];
    if (state.billingInfo.gstin) metaDetails.push(`GSTIN: ${state.billingInfo.gstin}`);
    if (state.billingInfo.pan) metaDetails.push(`PAN: ${state.billingInfo.pan}`);
    if (state.billingInfo.email) metaDetails.push(`Email: ${state.billingInfo.email}`);
    if (state.billingInfo.phone) metaDetails.push(`Phone: ${state.billingInfo.phone}`);

    const periodLine = item.billingPeriod
        ? `<div><span>${item.isAddonPurchase ? 'Validity:' : 'Billing Period:'}</span> <strong>${escapeHtml(item.billingPeriod)}</strong></div>`
        : '';

    const itemRows = items.map(line => `
        <tr>
            <td>
                <div style="font-weight:600;color:#0f172a;">${escapeHtml(line.name)}</div>
                ${line.subtitle ? `<div style="font-size:12px;color:#64748b;margin-top:2px;">${escapeHtml(line.subtitle)}</div>` : ''}
            </td>
            <td style="text-align:right;font-weight:700;color:#0f172a;">${escapeHtml(fmtCurrency(line.amount))}</td>
        </tr>
    `).join('');

    const html = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<title>${escapeHtml(docType)}_${escapeHtml(item.id)}</title>
<style>
  @page { size: A4; margin: 16mm; }
  body { font-family: Inter, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: #0f172a; margin: 0; padding: 24px; background: #fff; }
  .doc-wrap { max-width: 740px; margin: 0 auto; border: 1px solid #e2e8f0; border-radius: 12px; padding: 28px; }
  .doc-top { display: flex; justify-content: space-between; align-items: flex-start; border-bottom: 1px solid #e2e8f0; padding-bottom: 18px; margin-bottom: 18px; gap: 20px; }
  .doc-brand { font-size: 20px; font-weight: 800; margin: 0 0 6px 0; }
  .doc-muted { font-size: 13px; color: #475569; margin: 2px 0; }
  .doc-meta { text-align: right; font-size: 13px; line-height: 1.65; color: #334155; }
  .doc-meta span { color: #64748b; }
  .doc-badge { display: inline-block; padding: 3px 10px; border-radius: 999px; font-size: 11px; font-weight: 800; background: #f1f5f9; color: #0f172a; margin-bottom: 8px; }
  .bill-box { background: #f8fafc; border: 1px solid #e2e8f0; border-radius: 8px; padding: 14px 16px; margin-bottom: 20px; }
  .bill-label { font-size: 11px; font-weight: 700; letter-spacing: 0.06em; color: #64748b; margin-bottom: 6px; }
  table { width: 100%; border-collapse: collapse; margin-bottom: 18px; }
  th { text-align: left; font-size: 11px; letter-spacing: 0.06em; color: #64748b; border-bottom: 1px solid #cbd5e1; padding: 10px 6px; }
  th:last-child { text-align: right; }
  td { padding: 12px 6px; border-bottom: 1px solid #e2e8f0; font-size: 14px; }
  .summary { width: 280px; margin-left: auto; font-size: 14px; }
  .summary-row { display: flex; justify-content: space-between; padding: 5px 0; color: #334155; }
  .summary-total { border-top: 1.5px solid #0f172a; margin-top: 8px; padding-top: 10px; font-size: 16px; font-weight: 800; color: #0f172a; }
  .doc-foot { margin-top: 24px; padding-top: 14px; border-top: 1px dashed #cbd5e1; font-size: 12px; color: #64748b; }
  @media print { body { padding: 0; } .doc-wrap { border: none; padding: 0; } }
</style>
</head>
<body>
  <div class="doc-wrap">
    <div class="doc-top">
      <div>
        <div class="doc-badge">${escapeHtml(docType.toUpperCase())} &bull; ${escapeHtml(normStatus)}</div>
        <h1 class="doc-brand">BharathBots Technologies</h1>
        <p class="doc-muted">Machilipatnam, Andhra Pradesh, India</p>
        <p class="doc-muted">support@bharathbots.com</p>
      </div>
      <div class="doc-meta">
        <div><span>${escapeHtml(docType)} #:</span> <strong>${escapeHtml(item.id)}</strong></div>
        <div><span>Date:</span> <strong>${escapeHtml(item.date)}</strong></div>
        ${periodLine}
        <div><span>Method:</span> <strong>${escapeHtml(item.method)}</strong></div>
        <div><span>Payment Ref:</span> <strong>${escapeHtml(item.paymentRef || '—')}</strong></div>
      </div>
    </div>

    <div class="bill-box">
      <div class="bill-label">BILL TO</div>
      <div style="font-weight:700;font-size:15px;color:#0f172a;">${escapeHtml(billToName)}</div>
      <div style="font-size:13px;color:#475569;margin-top:4px;">${escapeHtml(billToAddress)}</div>
      ${metaDetails.length > 0 ? `<div style="font-size:12px;color:#334155;margin-top:6px;">${escapeHtml(metaDetails.join('  •  '))}</div>` : ''}
    </div>

    <table>
      <thead><tr><th>DESCRIPTION</th><th>AMOUNT</th></tr></thead>
      <tbody>${itemRows}</tbody>
    </table>

    <div class="summary">
      <div class="summary-row"><span>Subtotal</span><span>${escapeHtml(fmtCurrency(subtotal))}</span></div>
      <div class="summary-row"><span>${escapeHtml(taxLabel)}</span><span>${escapeHtml(fmtCurrency(gst))}</span></div>
      <div class="summary-row summary-total"><span>${escapeHtml(totalLabel)}</span><span>${escapeHtml(fmtCurrency(total))}</span></div>
    </div>

    <div class="doc-foot">
      Computer-generated ${escapeHtml(docType.toLowerCase())} from BharathBots Billing &bull; Ref: ${escapeHtml(item.paymentRef || item.id)}
    </div>
  </div>
  <script>window.onload = function() { setTimeout(function() { window.print(); }, 150); };<\/script>
</body>
</html>`;

    const printWin = window.open('', '_blank', 'width=860,height=720');
    if (printWin) {
        printWin.document.open();
        printWin.document.write(html);
        printWin.document.close();
        showToast('Print dialog opened — choose "Save as PDF" to download.', 'success');
    } else {
        // Fallback if browser blocked popup
        window.print();
    }
}

// ── Event Binding ──────────────────────────────────────────────

export function bindInvoiceModalEvents() {
    if (dom.btnDownloadInvoicePdf) {
        dom.btnDownloadInvoicePdf.addEventListener('click', function () {
            printOrDownloadActiveInvoice();
        });
    }

    // Export All History Button
    const btnExportAllHistory = document.getElementById('btnExportAllHistory');
    if (btnExportAllHistory) {
        btnExportAllHistory.addEventListener('click', function () {
            if (!state.paymentHistory || state.paymentHistory.length === 0) {
                showToast('No payment history to export.');
                return;
            }
            const escapeCsv = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`;
            const rows = [
                ['Document Type', 'Invoice / Receipt ID', 'Date', 'Description', 'Billing Period / Validity', 'Amount', 'Payment Method', 'Status'],
                ...state.paymentHistory.map(h => [
                    escapeCsv(h.documentType || 'Invoice'),
                    escapeCsv(h.id),
                    escapeCsv(h.date),
                    escapeCsv(h.subtitle ? `${h.description} (${h.subtitle})` : h.description),
                    escapeCsv(h.billingPeriod || '—'),
                    escapeCsv(h.amount),
                    escapeCsv(h.method),
                    escapeCsv(h.status)
                ])
            ];
            const csvContent = 'data:text/csv;charset=utf-8,' + rows.map(e => e.join(',')).join('\n');
            const encodedUri = encodeURI(csvContent);
            const link = document.createElement('a');
            link.setAttribute('href', encodedUri);
            link.setAttribute('download', `bharathbots_billing_history.csv`);
            document.body.appendChild(link);
            link.click();
            document.body.removeChild(link);
            showToast('Payment history exported.');
        });
    }
}
