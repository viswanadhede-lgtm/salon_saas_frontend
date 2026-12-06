// scripts/reports/report-builder.js
// Thin orchestrator for report-detail.html based on the '?type=' query string

import { supabase } from '../../lib/supabase.js';
import { updateKPIs, updateTable } from './report-modules/shared.js';

const REPORT_TYPES = {
    financial: {
        title: 'Financial Reports',
        subtitle: 'Revenue, payments, and discounts analysis',
        icon: 'dollar-sign',
        kpi1: { label: 'Total Revenue',       value: '\u20b92,82,900' },
        kpi2: { label: 'Total Transactions',   value: '2,142' },
        kpi3: { label: 'Average Ticket',       value: '\u20b91,320' },
        kpi4: { label: 'Total Discounts',      value: '\u20b912,450' },
        tableTitle: 'Detailed Records',
        headers: ['Date', 'Transaction Type', 'Description', 'Category', 'Payment Method', 'Amount', 'Status'],
        rows: [
            ['2024-03-21', 'Payment', 'Haircut & Styling', 'Service', 'Card', '\u20b91,200', '<span class="status-pill completed">Completed</span>'],
            ['2024-03-21', 'Payment', 'Skin Care Kit',     'Product', 'Cash', '\u20b9850',   '<span class="status-pill completed">Completed</span>']
        ]
    },
    bookings: {
        title: 'Bookings & Appointments',
        subtitle: 'Schedule utilization and appointment status',
        icon: 'calendar',
        kpi1: { label: 'Total Bookings', value: '1,245' },
        kpi2: { label: 'Completed',      value: '1,120' },
        kpi3: { label: 'Cancellations',  value: '85' },
        kpi4: { label: 'No-Shows',       value: '40' },
        tableTitle: 'Booking History',
        headers: ['Date', 'Time', 'Customer', 'Service', 'Staff', 'Duration', 'Status'],
        rows: [
            ['2024-03-21', '10:00 AM', 'Anita Sharma', 'Bridal Makeup', 'Sarah',   '2h',  '<span class="status-pill confirmed">Confirmed</span>'],
            ['2024-03-21', '12:30 PM', 'Raj Patel',    'Haircut',       'Michael', '45m', '<span class="status-pill pending">Pending</span>']
        ]
    },
    customers: {
        title: 'Customer Analytics',
        subtitle: 'Retention, acquisition, and feedback',
        icon: 'users',
        kpi1: { label: 'Total Customers',  value: 'Loading...' },
        kpi2: { label: 'New This Month',   value: 'Loading...' },
        kpi3: { label: 'Total Value',      value: 'Loading...' },
        kpi4: { label: 'Avg Bookings',     value: 'Loading...' },
        tableTitle: 'Customer Registry',
        headers: ['Joined Date', 'Customer Name', 'Phone', 'Total Visits', 'Total Spend', 'Last Visit', 'Status'],
        rows: []
    },
    services: {
        title: 'Service Performance',
        subtitle: 'Most popular and profitable services',
        icon: 'scissors',
        kpi1: { label: 'Top Service',        value: 'Haircut' },
        kpi2: { label: 'Services Performed', value: '4,210' },
        kpi3: { label: 'Service Revenue',    value: '\u20b94,12,000' },
        kpi4: { label: 'Avg Duration',       value: '45m' },
        tableTitle: 'Service Metrics',
        headers: ['Service Name', 'Category', 'Duration', 'Price', 'Times Booked', 'Revenue generated', 'Trend'],
        rows: [
            ["Women's Haircut", 'Hair', '45m', '\u20b9600',   '420', '\u20b92,52,000', '<span style="color:var(--emerald);">+12%</span>'],
            ['Basic Facial',    'Skin', '60m', '\u20b91200',  '150', '\u20b91,80,000', '<span style="color:var(--emerald);">+5%</span>']
        ]
    },
    products: {
        title: 'Inventory & Products',
        subtitle: 'Retail sales and stock levels',
        icon: 'package',
        kpi1: { label: 'Products Sold',    value: '520' },
        kpi2: { label: 'Retail Revenue',   value: '\u20b91,24,000' },
        kpi3: { label: 'Low Stock Items',  value: '12' },
        kpi4: { label: 'Inventory Value',  value: '\u20b948,000' },
        tableTitle: 'Inventory Log',
        headers: ['Product Name', 'Brand', 'Category', 'Stock Level', 'Price', 'Units Sold', 'Status'],
        rows: [
            ['Argan Oil Serum',      'Moroccanoil', 'Hair Care', '24', '\u20b91,500', '42',  '<span class="status-pill completed">In Stock</span>'],
            ['Volumizing Shampoo',   'Loreal',      'Hair Care', '3',  '\u20b9800',   '115', '<span class="status-pill pending">Low Stock</span>']
        ]
    },
    staff: {
        title: 'Staff & Attendance',
        subtitle: 'Employee performance and working hours',
        icon: 'user-check',
        kpi1: { label: 'Active Staff',  value: '18' },
        kpi2: { label: 'Total Hours',   value: '2,840' },
        kpi3: { label: 'Top Performer', value: 'Sarah M.' },
        kpi4: { label: 'Commission',    value: '\u20b942,000' },
        tableTitle: 'Staff Directory',
        headers: ['Staff Name', 'Role', 'Status', 'Appointments', 'Total Hours', 'Revenue', 'Rating'],
        rows: [
            ['Sarah M.', 'Senior Stylist', '<span class="status-pill active">Active</span>', '124', '160h', '\u20b985,000', '4.9/5'],
            ['Michael',  'Barber',         '<span class="status-pill active">Active</span>', '98',  '140h', '\u20b942,000', '4.7/5']
        ]
    },
    branch: {
        title: 'Branch Performance',
        subtitle: 'Multi-location comparative analysis',
        icon: 'map-pin',
        kpi1: { label: 'Active Branches', value: '3' },
        kpi2: { label: 'Top Branch',      value: 'Downtown' },
        kpi3: { label: 'Total Visits',    value: '4,210' },
        kpi4: { label: 'Growth YoY',      value: '+14%' },
        tableTitle: 'Branch Overview',
        headers: ['Branch Name', 'Manager', 'Staff Count', 'Monthly Visitors', 'Monthly Revenue', 'Growth', 'Status'],
        rows: [
            ['Downtown HQ', 'Ravi K.',  '12', '1,840', '\u20b94,50,000', '+18%', '<span class="status-pill active">Active</span>'],
            ['Indiranagar',  'Priya S.', '8',  '950',   '\u20b92,10,000', '+5%',  '<span class="status-pill active">Active</span>']
        ]
    },
    marketing: {
        title: 'Marketing ROI',
        subtitle: 'Campaign performance and conversion rates',
        icon: 'trending-up',
        kpi1: { label: 'Active Campaigns', value: '4' },
        kpi2: { label: 'Total Reach',      value: '12,400' },
        kpi3: { label: 'Conversions',      value: '840' },
        kpi4: { label: 'ROI',              value: '340%' },
        tableTitle: 'Campaign Tracking',
        headers: ['Campaign Name', 'Platform', 'Start Date', 'End Date', 'Spend', 'Conversions', 'Status'],
        rows: [
            ['Summer Special', 'Instagram', '2024-03-01', '2024-03-31', '\u20b95,000',  '142', '<span class="status-pill active">Running</span>'],
            ['Bridal Season',  'Facebook',  '2024-01-15', '2024-02-15', '\u20b912,000', '310', '<span class="status-pill completed">Completed</span>']
        ]
    },
    membership: {
        title: 'Memberships',
        subtitle: 'Active plans and recurring revenue',
        icon: 'award',
        kpi1: { label: 'Active Members', value: '420' },
        kpi2: { label: 'Monthly MRR',    value: '\u20b91,45,000' },
        kpi3: { label: 'Churn Rate',     value: '2.4%' },
        kpi4: { label: 'LTV',            value: '\u20b94,800' },
        tableTitle: 'Membership Logs',
        headers: ['Member Name', 'Tier', 'Join Date', 'Renewal Date', 'Monthly Fee', 'Total Value', 'Status'],
        rows: [
            ['Arjun Reddy', 'Gold Tier',   '2023-08-01', '2024-08-01', '\u20b9999', '\u20b98,000', '<span class="status-pill active">Active</span>'],
            ['Neha Gupta',  'Silver Tier', '2024-01-10', '2024-07-10', '\u20b9499', '\u20b91,500', '<span class="status-pill active">Active</span>']
        ]
    },
    expenses: {
        title: 'Expenses Report',
        subtitle: 'Track and analyse all business expenditures',
        icon: 'credit-card',
        backCat: null,
        kpi1: { label: 'Total Expenses',      value: 'Loading...' },
        kpi2: { label: 'Number of Expenses',  value: 'Loading...' },
        kpi3: { label: 'Avg Expense',         value: 'Loading...' },
        kpi4: null,
        tableTitle: 'Expense Records',
        headers: ['Date', 'Category', 'Amount', 'Notes', 'Added By'],
        rows: []
    },

    // ── FINANCIAL SUB-REPORTS ────────────────────────────────────────────────
    'fin-overview': {
        title: 'Financial Overview',
        subtitle: 'Executive P&L summary, gross revenue, net cash flow and operating margin',
        icon: 'bar-chart-2',
        backCat: 'financial',
        leftChartTitle: 'Inflow vs Outflow Trend',
        rightChartTitle: 'Outflow Cost Allocation',
        kpi1: { label: 'Gross Revenue',       value: 'Loading...' },
        kpi2: { label: 'Total Outflow',       value: 'Loading...' },
        kpi3: { label: 'Net Profit / Inflow', value: 'Loading...' },
        kpi4: { label: 'Operating Margin',    value: 'Loading...' },
        tableTitle: 'Financial Performance & Reconciliation Ledger',
        headers: ['Period', 'Bookings Rev', 'Retail Rev', 'Membership Rev', 'Gross Inflow', 'Discounts', 'Expenses', 'Refunds', 'Net Realized', 'Margin %'],
        rows: []
    },
    'fin-revenue': {
        title: 'Revenue Streams',
        subtitle: 'Income breakdown from bookings, product sales and memberships',
        icon: 'trending-up',
        backCat: 'financial',
        leftChartTitle: 'Multi-Stream Revenue Trend',
        rightChartTitle: 'Revenue Stream Contribution',
        kpi1: { label: 'Total Inflow',       value: 'Loading...' },
        kpi2: { label: 'Service Bookings',   value: 'Loading...' },
        kpi3: { label: 'Retail POS Sales',   value: 'Loading...' },
        kpi4: { label: 'Membership Plans',   value: 'Loading...' },
        tableTitle: 'Multi-Channel Income Ledger',
        headers: ['Reference #', 'Date & Time', 'Stream', 'Customer', 'Staff / Attribution', 'Gross Price', 'Discount', 'Final Paid', 'Status', 'Action'],
        rows: []
    },
    'fin-payments': {
        title: 'Payments & Collections',
        subtitle: 'Reconcile cash in drawer, UPI, cards, and digital settlements',
        icon: 'credit-card',
        backCat: 'financial',
        leftChartTitle: 'Daily Collections Volume',
        rightChartTitle: 'Payment Tender Split',
        kpi1: { label: 'Total Collected',    value: 'Loading...' },
        kpi2: { label: 'Cash in Drawer',     value: 'Loading...' },
        kpi3: { label: 'UPI & QR Codes',     value: 'Loading...' },
        kpi4: { label: 'Cards & Terminal',   value: 'Loading...' },
        tableTitle: 'Settlement & Payment Reconciliation Ledger',
        headers: ['Payment Ref', 'Date & Time', 'Order Ref', 'Stream', 'Payment Mode', 'Gross', 'Discount', 'Settled Amount', 'Notes'],
        rows: []
    },
    'fin-expenses': {
        title: 'Operating Expenses',
        subtitle: 'All salon expenditures, staff wages, supplies and utility bills',
        icon: 'shopping-cart',
        backCat: 'financial',
        leftChartTitle: 'Expense Outflow Timeline',
        rightChartTitle: 'Expenditure by Category',
        kpi1: { label: 'Total Expenses',       value: 'Loading...' },
        kpi2: { label: 'Top Cost Category',    value: 'Loading...' },
        kpi3: { label: 'Average Expense',      value: 'Loading...' },
        kpi4: { label: 'Expense-to-Rev Ratio', value: 'Loading...' },
        tableTitle: 'Salon Expenditure Audit Log',
        headers: ['Date', 'Expense Ref #', 'Category', 'Vendor / Recipient', 'Amount', 'Logged By', 'Notes / Bill Ref', 'Status'],
        rows: []
    },
    'fin-discounts': {
        title: 'Discounts & Deductions',
        subtitle: 'Track margin erosion across coupon codes, offers and member perks',
        icon: 'tag',
        backCat: 'financial',
        leftChartTitle: 'Discounts Given Timeline',
        rightChartTitle: 'Discounts Share by Type',
        kpi1: { label: 'Total Net Discounts',  value: 'Loading...' },
        kpi2: { label: 'Discount Erosion %',   value: 'Loading...' },
        kpi3: { label: 'Promotional Offers',   value: 'Loading...' },
        kpi4: { label: 'Coupons & Perks',      value: 'Loading...' },
        tableTitle: 'Discount Usages & Margin Erosion Audit',
        headers: ['Date & Time', 'Order Ref', 'Type', 'Discount Code/Name', 'Customer', 'Applied On', 'Gross Price', 'Discount Deducted', 'Net Paid', 'Staff'],
        rows: []
    },
    'fin-refunds': {
        title: 'Refunds & Returns',
        subtitle: 'Audit booking cancellations, POS product returns and membership refunds',
        icon: 'rotate-ccw',
        backCat: 'financial',
        leftChartTitle: 'Monthly Refund Payouts & Volume',
        rightChartTitle: 'Refunds by Source Stream',
        kpi1: { label: 'Total Refunded',     value: 'Loading...' },
        kpi2: { label: 'Refund Count',       value: 'Loading...' },
        kpi3: { label: 'Refund Rate',        value: 'Loading...' },
        kpi4: { label: 'Average Refund',     value: 'Loading...' },
        tableTitle: 'Refund Payouts & Reversal Audit Log',
        headers: ['Refund Date', 'Payment Ref', 'Original Order Ref', 'Stream', 'Customer', 'Original Total', 'Refund Amount', 'Payment Method', 'Notes / Reason'],
        rows: []
    },
    'fin-pending-dues': {
        title: 'Pending Dues & Receivables',
        subtitle: 'Track uncollected balances, customer aging dues and recovery',
        icon: 'clock',
        backCat: 'financial',
        leftChartTitle: 'Dues Created vs Recovered Timeline',
        rightChartTitle: 'Pending Dues by Stream',
        kpi1: { label: 'Total Pending Dues',   value: 'Loading...' },
        kpi2: { label: 'Pending Transactions', value: 'Loading...' },
        kpi3: { label: 'Average Due / Client', value: 'Loading...' },
        kpi4: { label: 'Dues Aging (>30 Days)',value: 'Loading...' },
        tableTitle: 'Outstanding Receivables & Debtor Ledger',
        headers: ['Invoice Ref', 'Date Created', 'Stream', 'Customer', 'Total Bill', 'Paid So Far', 'Balance Due', 'Aging', 'Action'],
        rows: []
    },

    // ── BOOKINGS SUB-REPORTS ─────────────────────────────────────────────────
    'bk-total': {
        title: 'Total Bookings',
        subtitle: 'All bookings across all statuses',
        icon: 'calendar',
        backCat: 'bookings',
        kpi1: { label: 'Total Bookings', value: 'Loading...' },
        kpi2: { label: 'Completed',      value: 'Loading...' },
        kpi3: { label: 'Cancelled',      value: 'Loading...' },
        kpi4: { label: 'No-Shows',       value: 'Loading...' },
        tableTitle: 'All Bookings',
        headers: ['Date', 'Time', 'Customer', 'Service', 'Staff', 'Amount', 'Payment', 'Status'],
        rows: []
    },
    'bk-completed': {
        title: 'Completed Bookings & Revenue',
        subtitle: 'Completed appointments, realized revenue, and service performance',
        icon: 'check-circle',
        backCat: 'bookings',
        kpi1: { label: 'Completed Bookings',        value: 'Loading...' },
        kpi2: { label: 'Completion Rate',            value: 'Loading...' },
        kpi3: { label: 'Completed Bookings Revenue', value: 'Loading...' },
        kpi4: { label: 'Avg Revenue per Booking',    value: 'Loading...' },
        tableTitle: 'Completed Booking Records',
        headers: ['Date', 'Time', 'Customer', 'Service', 'Staff', 'Amount', 'Payment', 'Status'],
        rows: []
    },
    'bk-cancelled': {
        title: 'Cancelled Bookings',
        subtitle: 'Cancellation count, reasons, and estimated revenue loss',
        icon: 'x-circle',
        backCat: 'bookings',
        kpi1: { label: 'Cancelled Bookings',      value: 'Loading...' },
        kpi2: { label: 'Cancellation Rate',        value: 'Loading...' },
        kpi3: { label: 'Estimated Value Affected', value: 'Loading...' },
        kpi4: { label: 'Same-Day Cancellations',   value: 'Loading...' },
        tableTitle: 'Cancelled Booking Records',
        headers: ['Date', 'Time', 'Customer', 'Service', 'Staff', 'Est. Value', 'Reason', 'Status'],
        rows: []
    },
    'bk-no-shows': {
        title: 'No-Show Bookings',
        subtitle: 'Missed appointments, repeat no-shows, and estimated loss',
        icon: 'user-x',
        backCat: 'bookings',
        kpi1: { label: 'No-Show Bookings',        value: 'Loading...' },
        kpi2: { label: 'Estimated Value Missed',   value: 'Loading...' },
        kpi3: { label: 'No-Show Rate',             value: 'Loading...' },
        kpi4: { label: 'Repeat No-Show Customers', value: 'Loading...' },
        tableTitle: 'No-Show Booking Records',
        headers: ['Date', 'Time', 'Customer', 'Phone', 'Services Missed', 'Staff Assigned', 'Missed Value', 'Status'],
        rows: []
    },
    'bk-refunds': {
        title: 'Refunded Bookings',
        subtitle: 'Refunded appointments, amounts, and refund status',
        icon: 'rotate-ccw',
        backCat: 'bookings',
        kpi1: { label: 'Refunded Bookings', value: 'Loading...' },
        kpi2: { label: 'Total Refunded',    value: 'Loading...' },
        kpi3: { label: 'Average Refund',    value: 'Loading...' },
        kpi4: { label: 'Refund Rate',       value: 'Loading...' },
        tableTitle: 'Refunded Booking Records',
        headers: ['Date', 'Time', 'Customer', 'Service', 'Method', 'Amount', 'Reason / Notes', 'Status'],
        rows: []
    },

    // ── CUSTOMERS SUB-REPORTS ────────────────────────────────────────────────
    'cust-metrics': {
        title: 'Customer Overview',
        subtitle: 'Executive overview of total, membership, VIP and loyal salon clientele',
        icon: 'users',
        backCat: 'customers',
        leftChartTitle: 'Total Customers vs. Total Revenue',
        rightChartTitle: 'Client Tier Distribution',
        kpi1: { label: 'Total Customers',            value: 'Loading...' },
        kpi2: { label: 'Membership Clients',         value: 'Loading...' },
        kpi3: { label: 'VIP Clients',                value: 'Loading...' },
        kpi4: { label: 'Loyal Customers (2+ Visits)', value: 'Loading...' },
        tableTitle: 'Customer Registry',
        headers: ['Customer', 'Joined Date', 'Total Visits', 'Total Spent', 'Bookings', 'Products', 'Membership', 'Discounts Saved', 'Last Visit', 'Tag', 'Action'],
        rows: []
    },
    'cust-insights': {
        title: 'Customer 360° Insights',
        subtitle: 'Single-customer lifetime profile, multi-channel spend & activity history',
        icon: 'user-check',
        backCat: 'customers',
        leftChartTitle: 'Monthly Spend Breakdown (Bookings, Products, Memberships)',
        rightChartTitle: 'Wallet-Share Distribution',
        kpi1: { label: 'Total Spent',            value: 'Loading...' },
        kpi2: { label: 'Spent on Bookings',      value: 'Loading...' },
        kpi3: { label: 'Spent on Products',      value: 'Loading...' },
        kpi4: { label: 'Spent on Memberships',   value: 'Loading...' },
        tableTitle: 'Customer Activity Ledger',
        headers: ['Date & Time', 'Service', 'Staff', 'Gross Total', 'Discount', 'Final Paid', 'Payment', 'Status'],
        rows: []
    },

    // ── PRODUCT SALES SUB-REPORTS ──────────────────────────────────────────
    'prod-overview': {
        title: 'Product Sales Overview',
        subtitle: 'Executive summary of retail performance for the selected date range and branch',
        icon: 'bar-chart-2',
        backCat: 'products',
        leftChartTitle: 'Sales Revenue Trend',
        rightChartTitle: 'Sales by Category',
        kpi1: { label: 'Total Sales',        value: 'Loading...' },
        kpi2: { label: 'Net Sales',          value: 'Loading...' },
        kpi3: { label: 'Quantity Sold',      value: 'Loading...' },
        kpi4: { label: 'Unique Products',    value: 'Loading...' },
        tableTitle: 'Sales Transactions',
        headers: ['Date & Time', 'Sale Ref', 'Customer', 'Product', 'Category', 'Staff', 'Qty', 'Gross Amount', 'Discount', 'Final Amount', 'Payment Method', 'Payment Status'],
        rows: []
    },
    'prod-wise': {
        title: 'Product-wise Sales Report',
        subtitle: 'Detailed sales performance, volume, and returns for each retail product SKU',
        icon: 'box',
        backCat: 'products',
        leftChartTitle: 'Product Sales Volume Trend',
        rightChartTitle: 'Top Products Volume Share',
        kpi1: { label: 'Total Products Sold',                 value: 'Loading...' },
        kpi2: { label: 'Top-Selling Product',                 value: 'Loading...' },
        kpi3: { label: 'Top Product Contribution',            value: 'Loading...' },
        kpi4: { label: 'Product Category Leader',             value: 'Loading...' },
        tableTitle: 'Product Performance & Sales Ledger',
        headers: ['Rank', 'Product', 'Category', 'Units Sold', 'Units Returned', 'Gross Sales', 'Discounts', 'Refund Amount', 'Net Sales', 'Volume Share'],
        rows: []
    },
    'prod-category': {
        title: 'Sales by Category',
        subtitle: 'Compare product categories and identify top revenue drivers',
        icon: 'grid',
        backCat: 'products',
        leftChartTitle: 'Category Revenue Comparison',
        rightChartTitle: 'Category Revenue Share',
        kpi1: { label: 'Active Categories',     value: 'Loading...' },
        kpi2: { label: 'Top Revenue Category', value: 'Loading...' },
        kpi3: { label: 'Total Items Sold',     value: 'Loading...' },
        kpi4: { label: 'Avg Category Revenue', value: 'Loading...' },
        tableTitle: 'Category Breakdown',
        headers: ['Category Name', 'Active Products', 'Units Sold', 'Units Returned', 'Gross Revenue', 'Discounts', 'Refunds', 'Net Revenue', 'Revenue %', 'Top Selling Product'],
        rows: []
    },
    'prod-transactions': {
        title: 'Sales Transactions Report',
        subtitle: 'Searchable ledger of individual retail POS sales and line items',
        icon: 'file-text',
        backCat: 'products',
        leftChartTitle: 'Daily POS Transaction Volume',
        rightChartTitle: 'Payment Method Breakdown',
        kpi1: { label: 'Total Invoices / Bills',   value: 'Loading...' },
        kpi2: { label: 'Gross Retail Billed',      value: 'Loading...' },
        kpi3: { label: 'Net Collected Amount',     value: 'Loading...' },
        kpi4: { label: 'Average Ticket Size (AOV)',value: 'Loading...' },
        tableTitle: 'POS Sales Ledger',
        headers: ['Date & Time', 'Bill / Sale Ref', 'Customer', 'Staff', 'Items & Qty', 'Gross Amount', 'Discount', 'Refunds', 'Net Amount', 'Payment Method', 'Payment Status'],
        rows: []
    },
    'prod-discounts': {
        title: 'Product Discounts Report',
        subtitle: 'Understand how discounts, coupons, and membership perks impact sales',
        icon: 'tag',
        backCat: 'products',
        leftChartTitle: 'Discounts vs Net Sales Trend',
        kpi1: { label: 'Total Discounts Given',   value: 'Loading...' },
        kpi2: { label: 'Discounted Transactions', value: 'Loading...' },
        kpi3: { label: 'Avg Discount / Bill',     value: 'Loading...' },
        kpi4: { label: 'Top Discount Driver',     value: 'Loading...' },
        tableTitle: 'Discount & Coupon Usage Log',
        headers: ['Date & Time', 'Sale Ref', 'Customer', 'Product', 'Category', 'Discount Type', 'Discount Name', 'Gross Amount', 'Discount Amount', 'Final Amount', 'Effective %'],
        rows: []
    },
    'prod-returns': {
        title: 'Product Returns & Refunds Report',
        subtitle: 'Track returned retail products, refunds, and their impact on net revenue',
        icon: 'rotate-ccw',
        backCat: 'products',
        leftChartTitle: 'Returns & Refunds Trend',
        rightChartTitle: 'Return Reasons Breakdown',
        kpi1: { label: 'Total Return Cases',  value: 'Loading...' },
        kpi2: { label: 'Units Returned',      value: 'Loading...' },
        kpi3: { label: 'Total Refund Value',  value: 'Loading...' },
        kpi4: { label: 'Product Return Rate', value: 'Loading...' },
        tableTitle: 'Product Returns Ledger',
        headers: ['Return Ref', 'Original Sale', 'Date', 'Product', 'Category', 'Qty', 'Product Value', 'Refunded Amount', 'Refund Method', 'Reason', 'Status'],
        rows: []
    },
    'prod-payments': {
        title: 'Sales Payments Report',
        subtitle: 'Reconcile sales against payments recorded across cash, UPI, card, and refunds',
        icon: 'credit-card',
        backCat: 'products',
        leftChartTitle: 'Daily Payment Collections Trend',
        rightChartTitle: 'Payment Tender Split',
        kpi1: { label: 'Total Collected',     value: 'Loading...' },
        kpi2: { label: 'Pending Dues',        value: 'Loading...' },
        kpi3: { label: 'Refunded Amount',     value: 'Loading...' },
        kpi4: { label: 'Net Liquid Realized', value: 'Loading...' },
        tableTitle: 'Sales Payment Reconciliation',
        headers: ['Payment Ref', 'Invoice Ref', 'Date & Time', 'Customer', 'Product', 'Category', 'Sale Total', 'Collected Amount', 'Payment Mode', 'Status'],
        rows: []
    },

    // ── MEMBERSHIPS SUB-REPORTS ──────────────────────────────────────────
    'mem-overview': {
        title: 'Memberships Overview',
        subtitle: 'Executive summary of subscription revenue, active member base, and benefits ROI',
        icon: 'bar-chart-2',
        backCat: 'memberships',
        leftChartTitle: 'Membership Revenue & Sales Trend',
        rightChartTitle: 'Active Members by Plan Tier',
        kpi1: { label: 'Total Membership Revenue', value: 'Loading...' },
        kpi2: { label: 'Active Members Base',      value: 'Loading...' },
        kpi3: { label: 'Total Benefits Redeemed',  value: 'Loading...' },
        kpi4: { label: 'Program Value (ROI)',      value: 'Loading...' },
        tableTitle: 'Recent Membership Activity & Subscriptions',
        headers: ['Date & Time', 'Sale Ref #', 'Member Name', 'Plan Name', 'Validity', 'Expiry Date', 'Final Amount', 'Payment Mode', 'Sold By Staff', 'Status'],
        rows: []
    },
    'mem-sales': {
        title: 'Membership Sales & Revenue',
        subtitle: 'Audit ledger for plan purchases, revenue collections, discounts, and staff sales attribution',
        icon: 'dollar-sign',
        backCat: 'memberships',
        leftChartTitle: 'Plan Sales Volume & Collections Trend',
        rightChartTitle: 'Collections by Payment Mode',
        kpi1: { label: 'Gross Billed Value',       value: 'Loading...' },
        kpi2: { label: 'Plan Discounts Given',     value: 'Loading...' },
        kpi3: { label: 'Net Realized Revenue',     value: 'Loading...' },
        kpi4: { label: 'Average Plan Ticket Size', value: 'Loading...' },
        tableTitle: 'Membership Sales & Payment Ledger',
        headers: ['Purchase Date', 'Invoice #', 'Customer Name', 'Phone', 'Plan Name', 'Validity', 'Gross Price', 'Discount', 'Net Paid', 'Payment Mode', 'Sold By (Staff)'],
        rows: []
    },
    'mem-members': {
        title: 'Active Members & Renewal Pipeline',
        subtitle: 'Member directory, upcoming expiry alerts, and actionable renewal call list',
        icon: 'users',
        backCat: 'memberships',
        leftChartTitle: 'Upcoming Expiry Horizon (Call Timeline)',
        rightChartTitle: 'Member Retention Breakdown',
        kpi1: { label: 'Total Active Members',     value: 'Loading...' },
        kpi2: { label: 'Expiring in 30 Days',      value: 'Loading...' },
        kpi3: { label: 'Expired Members',          value: 'Loading...' },
        kpi4: { label: 'Program Retention Rate',   value: 'Loading...' },
        tableTitle: 'Member Directory & Renewal Call List',
        headers: ['Customer Name', 'Phone Number', 'Active Plan', 'Join Date', 'Expiry Date', 'Days Remaining', 'Salon Visits Made', 'Total Salon Spend', 'Branch', 'Renewal Status'],
        rows: []
    },
    'mem-usage': {
        title: 'Member Benefits & Usage Analysis',
        subtitle: 'Track discounts enjoyed by members on appointments, salon visits frequency, and spend',
        icon: 'tag',
        backCat: 'memberships',
        leftChartTitle: 'Monthly Discounts Claimed vs Revenue Generated',
        rightChartTitle: 'Benefits Redeemed by Service Department',
        kpi1: { label: 'Discounts Given to Members', value: 'Loading...' },
        kpi2: { label: 'Member Salon Visits',         value: 'Loading...' },
        kpi3: { label: 'Total Service Spend',        value: 'Loading...' },
        kpi4: { label: 'Member Spend Multiplier',    value: 'Loading...' },
        tableTitle: 'Member Benefit Redemptions & Service Visit Log',
        headers: ['Date & Time', 'Booking / Bill Ref', 'Member Name', 'Membership Tier', 'Service / Product', 'Stylist / Staff', 'Standard Bill', 'Member Discount', 'Amount Paid', 'Benefit Status'],
        rows: []
    },
    'mem-cancellations': {
        title: 'Cancellations, Churn & Refunds',
        subtitle: 'Audit log of cancelled memberships, refund payouts, churn rate, and reasons',
        icon: 'rotate-ccw',
        backCat: 'memberships',
        leftChartTitle: 'Monthly Cancellation Volume & Refund Value',
        rightChartTitle: 'Cancellations by Plan Tier',
        kpi1: { label: 'Total Cancelled Plans',   value: 'Loading...' },
        kpi2: { label: 'Total Refund Value',      value: 'Loading...' },
        kpi3: { label: 'Program Churn Rate',      value: 'Loading...' },
        kpi4: { label: 'Avg Lifespan to Cancel',  value: 'Loading...' },
        tableTitle: 'Membership Cancellation & Refund Audit Log',
        headers: ['Cancellation Date', 'Original Purchase Date', 'Purchase Ref #', 'Customer Name', 'Phone', 'Plan Name', 'Original Paid', 'Refund Amount', 'Refund Mode', 'Days Active', 'Reason / Notes'],
        rows: []
    },
    'staff-overview': {
        title: 'Staff Overview',
        subtitle: 'Staff headcount, capacity timeline, status distribution and team performance leaderboard',
        icon: 'users',
        backCat: 'staff',
        leftChartTitle: 'Staff Capacity & Headcount Trend',
        rightChartTitle: 'Staff Status Distribution',
        kpi1: { label: 'Total Staff',                value: 'Loading...' },
        kpi2: { label: 'Average Bookings for staff',  value: 'Loading...' },
        kpi3: { label: 'Total revenue Generated',    value: 'Loading...' },
        kpi4: { label: 'Top Performer',              value: 'Loading...' },
        tableTitle: 'Staff Directory & Performance Leaderboard',
        headers: ['Staff Member', 'Role', 'Contact', 'Bookings', 'Service Rev', 'Retail Sales', 'Membership Sales', 'Total Revenue', 'Avg Ticket', 'Discount Given', 'Status', 'Action'],
        rows: []
    },
    'staff-insights': {
        title: 'Staff 360° Insights',
        subtitle: 'Full Staff Profile',
        icon: 'award',
        backCat: 'staff',
        leftChartTitle: 'Net Revenue Breakdown by Stream',
        rightChartTitle: 'Personal Revenue Contribution Mix',
        kpi1: { label: 'Total Revenue by Staff',  value: 'Loading...' },
        kpi2: { label: 'Bookings Revenue',        value: 'Loading...' },
        kpi3: { label: 'Product Sales Revenue',   value: 'Loading...' },
        kpi4: { label: 'Membership Sales',        value: 'Loading...' },
        kpi5: { label: 'Total Expenses',          value: 'Loading...', sub: 'Expenses recorded for this staff member' },
        tableTitle: 'Staff Activity & Transaction History',
        headers: ['Date & Time', 'Service / Items', 'Customer', 'Gross Amount', 'Discount', 'Final Paid', 'Payment Status', 'Status'],
        rows: []
    },
    'discount-usages': {
        title: 'Discount Usages',
        subtitle: 'Comprehensive breakdown of coupon redemptions, promotional offers, and membership benefits',
        icon: 'tag',
        backCat: 'discounts',
        leftChartTitle: 'Discounts Trend (Coupons vs Offers vs Memberships)',
        rightChartTitle: 'Discounts Share by Type',
        kpi1: { label: 'Total Discounts Given', value: 'Loading...' },
        kpi2: { label: 'Coupon Discounts',      value: 'Loading...' },
        kpi3: { label: 'Offer Discounts',       value: 'Loading...' },
        kpi4: { label: 'Membership Discounts',  value: 'Loading...' },
        tableTitle: 'Discount Usage History & Audit Ledger',
        headers: ['Date & Time', 'Customer', 'Staff', 'Type', 'Discount Name', 'Applied On', 'Gross Discount', 'Reversal', 'Net Discount', 'Status'],
        rows: []
    },
    'discounts': {
        title: 'Discount Usages',
        subtitle: 'Comprehensive breakdown of coupon redemptions, promotional offers, and membership benefits',
        icon: 'tag',
        backCat: 'discounts',
        leftChartTitle: 'Discounts Trend (Coupons vs Offers vs Memberships)',
        rightChartTitle: 'Discounts Share by Type',
        kpi1: { label: 'Total Discounts Given', value: 'Loading...' },
        kpi2: { label: 'Coupon Discounts',      value: 'Loading...' },
        kpi3: { label: 'Offer Discounts',       value: 'Loading...' },
        kpi4: { label: 'Membership Discounts',  value: 'Loading...' },
        tableTitle: 'Discount Usage History & Audit Ledger',
        headers: ['Date & Time', 'Customer', 'Staff', 'Type', 'Discount Name', 'Applied On', 'Gross Discount', 'Reversal', 'Net Discount', 'Status'],
        rows: []
    }
};

const TYPE_MODULE_MAP = {
    // Financial
    'financial':        './report-modules/financial.js',
    'fin-overview':     './report-modules/financial.js',
    'fin-revenue':      './report-modules/financial.js',
    'fin-payments':     './report-modules/financial.js',
    'fin-refunds':      './report-modules/financial.js',
    'fin-pending-dues': './report-modules/financial.js',
    'fin-discounts':    './report-modules/financial.js',
    'fin-expenses':     './report-modules/financial.js',
    'expenses':         './report-modules/financial.js',

    // Product Sales
    'prod-overview':     './report-modules/products-sales.js',
    'prod-wise':         './report-modules/products-sales.js',
    'prod-category':     './report-modules/products-sales.js',
    'prod-transactions': './report-modules/products-sales.js',
    'prod-discounts':    './report-modules/products-sales.js',
    'prod-returns':      './report-modules/products-sales.js',
    'prod-payments':     './report-modules/products-sales.js',

    // Memberships
    'mem-overview':      './report-modules/memberships.js',
    'mem-sales':         './report-modules/memberships.js',
    'mem-members':       './report-modules/memberships.js',
    'mem-usage':         './report-modules/memberships.js',
    'mem-cancellations': './report-modules/memberships.js',
    'memberships':       './report-modules/memberships.js',

    // Bookings
    'bookings':     './report-modules/bookings.js',
    'bk-total':     './report-modules/bookings.js',
    'bk-completed': './report-modules/bookings.js',
    'bk-cancelled': './report-modules/bookings.js',
    'bk-no-shows':  './report-modules/bookings.js',
    'bk-refunds':   './report-modules/bookings.js',

    // Customers
    'customers':     './report-modules/customers.js',
    'cust-metrics':  './report-modules/customers.js',
    'cust-insights': './report-modules/customers.js',

    // Staff
    'staff':          './report-modules/staff.js?v=8',
    'staff-overview': './report-modules/staff.js?v=8',
    'staff-insights': './report-modules/staff.js?v=8',

    // Discounts
    'discount-usages': './report-modules/discounts.js?v=1',
    'discounts':       './report-modules/discounts.js?v=1',

    // Misc
    'membership': './report-modules/memberships.js',
    'marketing':  './report-modules/misc.js',
    'products':   './report-modules/misc.js'
};

// ============================================================
// Report Date Range Popover Modal Controller
// ============================================================
function initReportDateFilterModal() {
    const btnModal       = document.getElementById('btnDateFilterModal');
    const menu           = document.getElementById('reportDateFilterMenu');
    const labelEl        = document.getElementById('dateFilterLabel');
    const presetsView    = document.getElementById('datePresetsView');
    const customView     = document.getElementById('dateCustomView');
    const btnBackPresets = document.getElementById('btnBackToPresets');
    const startInput     = document.getElementById('filterStartDate');
    const endInput       = document.getElementById('filterEndDate');
    const btnReset       = document.getElementById('btnFilterReset');
    const btnApply       = document.getElementById('btnApplyFilters');
    const radios         = document.querySelectorAll('input[name="reportPresetDate"]');

    if (!btnModal || !menu) return;

    let activePreset = 'last_30_days';
    let isCustomMode = false;

    const toIso = (d) => new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];

    const calculatePreset = (val) => {
        const now = new Date();
        const y   = now.getFullYear();
        const m   = now.getMonth();
        const d   = now.getDate();

        if (val === 'today') {
            const todayStr = toIso(now);
            return { start: todayStr, end: todayStr, label: 'Today' };
        }
        if (val === 'last_7_days' || val === 'one_week') {
            const past7 = new Date(now);
            past7.setDate(d - 6);
            return { start: toIso(past7), end: toIso(now), label: 'Last 7 Days' };
        }
        if (val === 'last_30_days' || val === 'one_month') {
            const past30 = new Date(now);
            past30.setDate(d - 29);
            return { start: toIso(past30), end: toIso(now), label: 'Last 30 Days' };
        }
        if (val === 'all_time') {
            return { start: '2000-01-01', end: '2099-12-31', label: 'All Time' };
        }
        if (val === 'last_3_months') {
            const threeMonthsAgo = new Date(now);
            threeMonthsAgo.setMonth(m - 3);
            return { start: toIso(threeMonthsAgo), end: toIso(now), label: 'Last 3 Months' };
        }
        if (val === 'last_6_months') {
            const sixMonthsAgo = new Date(now);
            sixMonthsAgo.setMonth(m - 6);
            return { start: toIso(sixMonthsAgo), end: toIso(now), label: 'Last 6 Months' };
        }
        if (val === 'last_12_months' || val === 'one_year') {
            const oneYearAgo = new Date(now);
            oneYearAgo.setFullYear(y - 1);
            return { start: toIso(oneYearAgo), end: toIso(now), label: 'Last 12 Months' };
        }
        return null;
    };

    const showPresetsView = () => {
        isCustomMode = false;
        if (presetsView) presetsView.style.display = 'block';
        if (customView) customView.style.display = 'none';
        if (window.feather) window.feather.replace();
    };

    const showCustomView = () => {
        isCustomMode = true;
        if (presetsView) presetsView.style.display = 'none';
        if (customView) customView.style.display = 'block';
        if (window.feather) window.feather.replace();
    };

    const setRadioChecked = (val) => {
        radios.forEach(r => {
            r.checked = (r.value === val);
        });
        activePreset = val;
    };

    // Toggle popover menu
    btnModal.onclick = (e) => {
        e.stopPropagation();
        const willShow = !menu.classList.contains('show');
        if (willShow) {
            setRadioChecked(activePreset);
            if (!isCustomMode) {
                showPresetsView();
            } else {
                showCustomView();
            }
            menu.classList.add('show');
            if (window.feather) window.feather.replace();
        } else {
            menu.classList.remove('show');
        }
    };

    // Close when clicking outside
    document.addEventListener('click', (e) => {
        if (!menu.contains(e.target) && !btnModal.contains(e.target)) {
            menu.classList.remove('show');
        }
    });

    // Preset radio selection
    radios.forEach(radio => {
        radio.addEventListener('click', () => {
            radios.forEach(r => {
                if (r !== radio) r.checked = false;
            });
            radio.checked = true;
        });

        radio.addEventListener('change', () => {
            if (radio.value === 'custom') {
                showCustomView();
                if (startInput) startInput.focus();
                return;
            }
            setRadioChecked(radio.value);

            const preset = calculatePreset(radio.value);
            if (preset && startInput && endInput) {
                startInput.value = preset.start;
                endInput.value   = preset.end;
                activePreset = radio.value;
                isCustomMode = false;
                if (labelEl) labelEl.textContent = preset.label;
                menu.classList.remove('show');
                if (btnApply) btnApply.click();
            }
        });
    });

    // Support clicking label of custom dates
    const labelCustom = document.getElementById('labelCustomDates');
    if (labelCustom) {
        labelCustom.onclick = (e) => {
            const radioCustom = document.getElementById('radioCustomDates');
            if (radioCustom) radioCustom.checked = true;
            showCustomView();
        };
    }

    // Back button in Custom view
    if (btnBackPresets) {
        btnBackPresets.onclick = (e) => {
            e.stopPropagation();
            showPresetsView();
        };
    }

    // Default to Last 30 Days on initial load
    const initialPreset = calculatePreset('last_30_days');
    if (initialPreset && startInput && endInput && !startInput.value && !endInput.value) {
        startInput.value = initialPreset.start;
        endInput.value   = initialPreset.end;
        if (labelEl) labelEl.textContent = 'Last 30 Days';
        setRadioChecked('last_30_days');
    }

    // Reset button: resets to Last 30 Days, switches to Presets view, closes modal, reloads
    if (btnReset) {
        btnReset.onclick = (e) => {
            e.stopPropagation();
            const preset = calculatePreset('last_30_days');
            if (preset && startInput && endInput) {
                startInput.value = preset.start;
                endInput.value   = preset.end;
                setRadioChecked('last_30_days');
                if (labelEl) labelEl.textContent = 'Last 30 Days';
            }
            showPresetsView();
            menu.classList.remove('show');
            if (btnApply) btnApply.click();
        };
    }

    // Apply button: updates label based on current mode and closes menu
    if (btnApply) {
        btnApply.addEventListener('click', () => {
            menu.classList.remove('show');
            if (isCustomMode) {
                if (startInput && endInput && startInput.value && endInput.value) {
                    if (startInput.value > endInput.value) {
                        const tmp = startInput.value;
                        startInput.value = endInput.value;
                        endInput.value = tmp;
                    }
                    const fmtD = (s) => new Date(s).toLocaleDateString('en-IN', { day: '2-digit', month: 'short' });
                    if (labelEl) labelEl.textContent = `${fmtD(startInput.value)} - ${fmtD(endInput.value)}`;
                    setRadioChecked('custom');
                } else if (labelEl) {
                    labelEl.textContent = 'Custom Dates';
                    setRadioChecked('custom');
                }
            } else {
                const preset = calculatePreset(activePreset);
                if (labelEl && preset) labelEl.textContent = preset.label;
            }
        });
    }

    if (window.feather) window.feather.replace();
}

document.addEventListener('DOMContentLoaded', async () => {
    // 0. Initialize Date Range Filter Popover Modal
    initReportDateFilterModal();
    // 1. Read ?type= from URL
    const urlParams = new URLSearchParams(window.location.search);
    let type = urlParams.get('type') || 'financial';

    // Redirect legacy Overview bookmarks directly to standalone pages
    if (type === 'staff-overview' || type === 'staff') {
        window.location.replace('staff-report.html');
        return;
    }
    if (type === 'cust-metrics' || type === 'customers') {
        window.location.replace('customers-report.html');
        return;
    }

    // Normalize: fall back to financial if type is unrecognised
    if (!REPORT_TYPES[type]) {
        type = 'financial';
    }

    const data = REPORT_TYPES[type];
    data.type  = type;
    console.log('[report-builder] Initializing "' + type + '" report views.');

    // 2. Update page title
    document.title = data.title + ' - BharathBots Reports';

    // 3. Update header elements
    const titleEl           = document.getElementById('reportTitle');
    const subtitleEl        = document.getElementById('reportSubtitle');
    const leftChartTitleEl  = document.getElementById('leftChartTitle');
    const rightChartTitleEl = document.getElementById('rightChartTitle');

    if (titleEl)           titleEl.textContent           = data.title;
    if (subtitleEl)        subtitleEl.textContent        = data.subtitle;
    if (leftChartTitleEl && data.leftChartTitle) {
        leftChartTitleEl.textContent = data.leftChartTitle;
    }
    if (rightChartTitleEl) {
        if (data.rightChartTitle) {
            rightChartTitleEl.textContent = data.rightChartTitle;
        } else {
            rightChartTitleEl.textContent = (type === 'bk-total') ? 'Booking Status Distribution' : 'Distribution';
        }
    }

    // 4. Wire Back breadcrumb
    const backLinkEl = document.getElementById('reportBackLink');
    if (backLinkEl) {
        if (type === 'staff-insights') {
            backLinkEl.textContent = '\u2190 Back to Staff Report';
            backLinkEl.href        = 'staff-report.html';
        } else if (type === 'cust-insights') {
            backLinkEl.textContent = '\u2190 Back to Customer Report';
            backLinkEl.href        = 'customers-report.html';
        } else if (data.backCat) {
            const catLabels = {
                financial:   'Financial',
                bookings:    'Bookings',
                customers:   'Customers',
                staff:       'Staff',
                products:    'Product Sales',
                memberships: 'Memberships',
                membership:  'Memberships',
                discounts:   'Discount Usages'
            };
            backLinkEl.textContent = '\u2190 Back to ' + (catLabels[data.backCat] || data.backCat) + ' Reports';
            backLinkEl.href        = 'report-category.html?cat=' + data.backCat;
        } else {
            backLinkEl.textContent = '\u2190 Back to Report Library';
            backLinkEl.href        = 'reports.html';
        }
    }

    // 4.1 Wire Segmented Sub-Report Nav Strip (Active across all report modules)
    const navStripEl = document.getElementById('subReportNavStrip');
    if (navStripEl) {
        let catKey = data.backCat || (
            type.startsWith('bk-')    ? 'bookings' :
            type.startsWith('fin-')   ? 'financial' :
            type.startsWith('cust-')  ? 'customers' :
            type.startsWith('staff-') ? 'staff' :
            type.startsWith('prod-')  ? 'products' :
            type.startsWith('mem-')   ? 'memberships' : ''
        );

        const categoryTabsMap = {
            bookings: [
                { type: 'bk-total',     label: 'Total Bookings',     icon: 'calendar' },
                { type: 'bk-completed', label: 'Completed Bookings', icon: 'check-circle' },
                { type: 'bk-cancelled', label: 'Cancelled Bookings', icon: 'x-circle' },
                { type: 'bk-no-shows',  label: 'No-Shows',           icon: 'user-x' },
                { type: 'bk-refunds',   label: 'Refunded Bookings',  icon: 'rotate-ccw' }
            ],
            financial: [
                { type: 'fin-overview',     label: 'Overview',               icon: 'bar-chart-2' },
                { type: 'fin-revenue',      label: 'Revenue Streams',        icon: 'trending-up' },
                { type: 'fin-payments',     label: 'Payments & Collections', icon: 'credit-card' },
                { type: 'fin-expenses',     label: 'Operating Expenses',     icon: 'shopping-cart' },
                { type: 'fin-discounts',    label: 'Discounts',              icon: 'tag' },
                { type: 'fin-refunds',      label: 'Refunds & Returns',      icon: 'rotate-ccw' },
                { type: 'fin-pending-dues', label: 'Pending Dues',           icon: 'clock' }
            ],
            customers: [
                { type: 'cust-metrics',  label: 'Customer Overview',      icon: 'users',      href: 'customers-report.html' },
                { type: 'cust-insights', label: 'Customer 360° Insights', icon: 'user-check', href: 'report-detail.html?type=cust-insights&cat=customers' }
            ],
            staff: [
                { type: 'staff-overview', label: 'Staff Overview',      icon: 'users', href: 'staff-report.html' },
                { type: 'staff-insights', label: 'Staff 360° Insights', icon: 'award', href: 'report-detail.html?type=staff-insights&cat=staff' }
            ],
            products: [
                { type: 'prod-overview',     label: 'Sales Overview',     icon: 'bar-chart-2' },
                { type: 'prod-wise',         label: 'Product-wise Sales', icon: 'box' },
                { type: 'prod-category',     label: 'Sales by Category',  icon: 'grid' },
                { type: 'prod-discounts',    label: 'Discounts',          icon: 'tag' },
                { type: 'prod-returns',      label: 'Returns & Refunds',  icon: 'rotate-ccw' }
            ],
            memberships: [
                { type: 'mem-overview',      label: 'Overview',                  icon: 'bar-chart-2' },
                { type: 'mem-sales',         label: 'Sales & Revenue',           icon: 'dollar-sign' },
                { type: 'mem-members',       label: 'Active Members & Renewals', icon: 'users' },
                { type: 'mem-usage',         label: 'Benefits & Usage',          icon: 'tag' },
                { type: 'mem-cancellations', label: 'Cancellations & Refunds',   icon: 'rotate-ccw' }
            ],
            membership: [
                { type: 'mem-overview',      label: 'Overview',                  icon: 'bar-chart-2' },
                { type: 'mem-sales',         label: 'Sales & Revenue',           icon: 'dollar-sign' },
                { type: 'mem-members',       label: 'Active Members & Renewals', icon: 'users' },
                { type: 'mem-usage',         label: 'Benefits & Usage',          icon: 'tag' },
                { type: 'mem-cancellations', label: 'Cancellations & Refunds',   icon: 'rotate-ccw' }
            ]
        };

        const tabs = categoryTabsMap[catKey] || null;
        if (tabs && tabs.length > 1) {
            navStripEl.innerHTML = tabs.map(tab => {
                const isActive = (tab.type === type);
                const tabHref = tab.href || `report-detail.html?type=${tab.type}&cat=${catKey}`;
                return `
                    <a href="${tabHref}" 
                       class="sub-report-nav-pill ${isActive ? 'active' : ''}"
                       title="${tab.label}">
                        <i data-feather="${tab.icon}"></i>
                        <span>${tab.label}</span>
                    </a>
                `;
            }).join('');
            navStripEl.style.display = 'inline-flex';
            if (typeof feather !== 'undefined') feather.replace();
        } else {
            navStripEl.style.display = 'none';
            navStripEl.innerHTML = '';
        }
    }

    // 5. Set table section title
    const tableHeaderTitle = document.getElementById('tableTitleText') || document.querySelector('.data-table-container .table-header h2');
    if (tableHeaderTitle && data.tableTitle) {
        tableHeaderTitle.textContent = data.tableTitle;
    }

    // 6. Render KPI cards or Snapshot panel
    const snapPanel  = document.getElementById('bkSnapshotPanel');
    const snapComp   = document.getElementById('bkCompletedSnapshotPanel');
    const snapCanc   = document.getElementById('bkCancelledSnapshotPanel');
    const snapNoShow = document.getElementById('bkNoShowSnapshotPanel');
    const snapRefund = document.getElementById('bkRefundSnapshotPanel');
    const kpiRow     = document.getElementById('kpiRow');

    const isSnapshotReport = ['bk-total', 'bk-completed', 'bk-cancelled', 'bk-no-shows', 'bk-refunds'].includes(type);
    if (isSnapshotReport) {
        if (snapPanel)  snapPanel.style.display  = (type === 'bk-total')     ? 'block' : 'none';
        if (snapComp)   snapComp.style.display   = (type === 'bk-completed') ? 'block' : 'none';
        if (snapCanc)   snapCanc.style.display   = (type === 'bk-cancelled') ? 'block' : 'none';
        if (snapNoShow) snapNoShow.style.display = (type === 'bk-no-shows')  ? 'block' : 'none';
        if (snapRefund) snapRefund.style.display = (type === 'bk-refunds')   ? 'block' : 'none';
        if (kpiRow)     kpiRow.style.display     = 'none';
    } else {
        if (snapPanel)  snapPanel.style.display  = 'none';
        if (snapComp)   snapComp.style.display   = 'none';
        if (snapCanc)   snapCanc.style.display   = 'none';
        if (snapNoShow) snapNoShow.style.display = 'none';
        if (snapRefund) snapRefund.style.display = 'none';
        if (kpiRow)     kpiRow.style.display     = 'grid';
        updateKPIs(data.kpi1, data.kpi2, data.kpi3, data.kpi4, data.kpi5 || null);
    }

    // 7. Delegate to the category module
    const modulePath = TYPE_MODULE_MAP[type] || './report-modules/misc.js';
    try {
        const reportModule = await import(modulePath);
        if (reportModule && typeof reportModule.render === 'function') {
            await reportModule.render(data, supabase, type);
        } else {
            updateTable(data.headers, data.rows || []);
        }
    } catch (err) {
        console.error('[report-builder] Failed to load module "' + type + '":', err);
        updateTable(data.headers, data.rows || []);
    }
});
