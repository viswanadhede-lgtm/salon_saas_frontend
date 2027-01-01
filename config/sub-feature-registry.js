/**
 * config/sub-feature-registry.js
 * ─────────────────────────────────────────────────────────────────────────────
 * SUB-FEATURE REGISTRY — Granular action-level permissions definition.
 * ─────────────────────────────────────────────────────────────────────────────
 *
 * PURPOSE:
 *   Defines micro-permissions, action buttons, and sensitive operations
 *   within each application page that can be individually allowed or
 *   restricted based on a user's assigned role.
 *
 * ARCHITECTURAL RULE:
 *   - Feature (feature-registry.js) controls PAGE ACCESS (can the user visit the route?).
 *   - Sub-Feature (this file) controls IN-PAGE ACTIONS (can the user create, edit,
 *     delete, refund, export, or modify data on that page?).
 *
 * SECTIONS:
 *   1. SUB_FEATURES     — Flat dictionary of all granular action keys.
 *   2. SUB_FEATURES_MAP — Parent-to-children mapping connecting each feature
 *                         in FEATURES to its array of granular sub-features.
 *                         Used by Roles & Permissions UI and Auth Guard.
 *
 * HOW TO UPDATE:
 *   - New action button added   → Add key to SUB_FEATURES + entry in SUB_FEATURES_MAP
 *   - Action removed/deprecated → Delete key from SUB_FEATURES and SUB_FEATURES_MAP
 *   - Read-only / Hub pages     → Map to empty array [] (displays "No granular actions")
 * ─────────────────────────────────────────────────────────────────────────────
 */

import { FEATURES } from './feature-registry.js';


// ─────────────────────────────────────────────────────────────────────────────
// SECTION 1 — SUB_FEATURES
// Flat dictionary of all granular action keys across the app.
// ─────────────────────────────────────────────────────────────────────────────
export const SUB_FEATURES = {

    // =========================================================================
    // GROUP A — CORE SYSTEM FEATURES (Sidebar Pages 1 to 22)
    // =========================================================================

    // ── Page 1: Dashboard (dashboard.html) ───────────────────────────────────
    // (View-only KPI overview — "+ New Booking" action lives in the Global Header)
    DASHBOARD_CREATE_BOOKING:            'dashboard_create_booking',

    // ── Page 2: Bookings (bookings.html) ─────────────────────────────────────
    CREATE_BOOKING:                      'create_booking',
    UPDATE_BOOKING:                      'update_booking',
    CANCEL_BOOKING:                      'cancel_booking',
    COLLECT_PAYMENT:                     'collect_payment',
    BOOKING_REFUND:                      'booking_refund',
    REBOOK_BOOKING:                      'rebook_booking',

    // ── Page 3: Customers (customers.html) ───────────────────────────────────
    CUSTOMER_CREATE:                     'customer_create',
    CUSTOMER_EDIT:                       'customer_edit',
    CUSTOMER_DELETE:                     'customer_delete',
    CUSTOMER_EXPORT:                     'customer_export',

    // ── Page 4: Staff (staff.html) ───────────────────────────────────────────
    CREATE_STAFF:                        'create_staff',
    UPDATE_STAFF:                        'update_staff',
    DELETE_STAFF:                        'delete_staff',

    // ── Page 5: Staff Schedules (staff-schedule.html) ────────────────────────
    CREATE_STAFF_SCHEDULE:               'create_staff_schedule',
    EDIT_STAFF_SCHEDULE:                 'edit_staff_schedule',
    DELETE_STAFF_SCHEDULE:               'delete_staff_schedule',

    // ── Page 6: Services & Packages (services.html) ──────────────────────────
    CREATE_SERVICE:                      'create_service',
    UPDATE_SERVICE:                      'update_service',
    DELETE_SERVICE:                      'delete_service',
    CREATE_SERVICE_CATEGORY:             'create_service_category',
    UPDATE_SERVICE_CATEGORY:             'update_service_category',
    DELETE_SERVICE_CATEGORY:             'delete_service_category',
    CREATE_PACKAGE:                      'create_package',
    UPDATE_PACKAGE:                      'update_package',
    DELETE_PACKAGE:                      'delete_package',

    // ── Page 7: Point of Sale (pos.html) ─────────────────────────────────────
    POS_CHECKOUT:                        'pos_checkout',
    POS_CREATE_CUSTOMER:                 'pos_create_customer',

    // ── Page 8: Inventory & Products (products.html) ─────────────────────────
    CREATE_PRODUCT:                      'create_product',
    UPDATE_PRODUCT:                      'update_product',
    DELETE_PRODUCT:                      'delete_product',
    CREATE_PRODUCT_CATEGORY:             'create_product_category',
    UPDATE_PRODUCT_CATEGORY:             'update_product_category',
    DELETE_PRODUCT_CATEGORY:             'delete_product_category',

    // ── Page 9: Sales History (sales-history.html) ───────────────────────────
    POS_ISSUE_REFUND:                    'pos_issue_refund',
    POS_EXPORT_SALES:                    'pos_export_sales',

    // ── Page 10: Pending Payments (pending-payments.html) ────────────────────
    PENDING_PAYMENTS_COLLECT:            'pending_payments_collect',

    // ── Page 11: Payments History (payments-history.html) ────────────────────
    PAYMENTS_HISTORY_EXPORT:             'payments_history_export',

    // ── Page 12: Marketing: Offers (offers.html) ─────────────────────────────
    CREATE_OFFER:                        'create_offer',
    UPDATE_OFFER:                        'update_offer',
    DELETE_OFFER:                        'delete_offer',

    // ── Page 13: Marketing: Coupons (coupons.html) ───────────────────────────
    CREATE_COUPON:                       'create_coupon',
    UPDATE_COUPON:                       'update_coupon',
    DELETE_COUPON:                       'delete_coupon',

    // ── Page 14: Marketing: Memberships (memberships.html) ───────────────────
    CREATE_MEMBERSHIP:                   'create_membership',
    UPDATE_MEMBERSHIP:                   'update_membership',
    DELETE_MEMBERSHIP:                   'delete_membership',
    ASSIGN_MEMBERSHIP:                   'assign_membership',
    RENEW_MEMBERSHIP:                    'renew_membership',
    CANCEL_MEMBERSHIP:                   'cancel_membership',
    REFUND_MEMBERSHIP:                   'refund_membership',
    EXPORT_MEMBERSHIP_USAGE:             'export_membership_usage',


    // ── Page 16: Analytics Overview (overview.html) ──────────────────────────
    // (View-only analytics dashboard — no granular action keys)

    // ── Page 17: Reports (reports.html) ──────────────────────────────────────
    REPORT_VIEW_BASIC:                   'report_view_basic',
    REPORT_FINANCIAL_VIEW:               'report_financial_view',
    REPORT_STAFF_PERFORMANCE_VIEW:       'report_staff_performance_view',
    REPORT_BOOKINGS_VIEW:                'report_bookings_view',
    REPORT_CUSTOMERS_VIEW:               'report_customers_view',
    REPORT_PRODUCT_SALES_VIEW:           'report_product_sales_view',
    REPORT_DISCOUNT_USAGES_VIEW:         'report_discount_usages_view',
    REPORT_MEMBERSHIPS_VIEW:             'report_memberships_view',

    // ── Page 18: Expenses (expenses.html) ────────────────────────────────────
    EXPENSES_CREATE:                     'expenses_create',
    EXPENSES_UPDATE:                     'expenses_update',
    EXPENSES_DELETE:                     'expenses_delete',

    // ── Page 19: Company Settings (company.html) ─────────────────────────────
    // (Settings navigation hub — individual settings sub-pages are configured in Group B)

    // ── Page 20: Users & Access (users.html) ─────────────────────────────────
    USER_CREATE:                         'user_create',
    USER_UPDATE:                         'user_update',
    USER_DELETE:                         'user_delete',

    // ── Page 21: Roles & Permissions (roles-permissions.html) ───────────────
    ROLE_CREATE:                         'role_create',
    ROLE_UPDATE:                         'role_update',
    ROLE_DELETE:                         'role_delete',

    // ── Page 22: Billing & Subscription (billing-subscription.html) ──────────
    BILLING_CHANGE_PLAN:                 'billing_change_plan',
    BILLING_MANAGE_ADDONS:               'billing_manage_addons',
    BILLING_EDIT_INFO:                   'billing_edit_info',
    BILLING_EXPORT_HISTORY:              'billing_export_history',
    BILLING_CANCEL_SUBSCRIPTION:         'billing_cancel_subscription',
    BILLING_RENEW_SUBSCRIPTION:          'billing_renew_subscription',


    // =========================================================================
    // GROUP B — SUPPORTING FEATURES (Sub-pages 23 to 44)
    // =========================================================================

    // ── Page 23: Today's Revenue (todays-revenue.html) ───────────────────────
    // (View-only KPI drill-down — no granular action keys)

    // ── Page 24: Upcoming Appointments (upcoming-appointments.html) ──────────
    UPCOMING_COLLECT_PAYMENT:            'upcoming_collect_payment',

    // ── Page 25: Completed Appointments (completed-appointments.html) ────────
    // (View-only appointments log — no granular action keys)

    // ── Page 26: No-Shows & Cancellations (no-shows-cancellations.html) ───────
    // (View-only cancellation log — no granular action keys)

    // ── Page 27: Report Category (report-category.html) ──────────────────────
    // (View-only category navigation hub — no granular action keys)

    // ── Page 28: Report Detail (report-detail.html) ──────────────────────────
    REPORT_DETAIL_EXPORT:                'report_detail_export',

    // ── Page 29: Branches (branches.html) ────────────────────────────────────
    BRANCH_PROFILE_VIEW:                 'branch_profile_view',
    BRANCH_CREATE:                       'branch_create',
    BRANCH_UPDATE:                       'branch_update',
    BRANCH_DELETE:                       'branch_delete',
    BRANCH_SWITCH:                       'branch_switch',

    // ── Unified Company Settings (settings-company.html) ─────────────────────
    SAVE_COMPANY_SETTINGS:               'save_company_settings',

    // ── Page 30: Business Settings (settings-business.html) ──────────────────
    SAVE_BUSINESS_SETTINGS:              'save_business_settings',

    // ── Page 31: Contact Settings (settings-contact.html) ────────────────────
    SAVE_CONTACT_SETTINGS:               'save_contact_settings',

    // ── Page 32: Business Hours (settings-hours.html) ────────────────────────
    SAVE_HOURS_SETTINGS:                 'save_hours_settings',

    // ── Page 33: Tax & Compliance (settings-tax.html) ────────────────────────
    SAVE_TAX_SETTINGS:                   'save_tax_settings',

    // ── Page 34: Payment Methods (settings-payments.html) ────────────────────
    SAVE_PAYMENTS_SETTINGS:              'save_payments_settings',

    // ── Page 35: Notifications Settings (settings-notifications.html) ────────
    SAVE_NOTIFICATIONS_SETTINGS:         'save_notifications_settings',

    // ── Page 36: Invoice Settings Hub (settings-invoice.html) ─────────────────
    // (Navigation hub — specific invoice templates configured in Pages 37 to 40)

    // ── Page 37: Common Invoice Settings (settings-invoice-common.html) ──────
    SAVE_INVOICE_COMMON:                 'save_invoice_common',

    // ── Page 38: Booking Invoice Settings (settings-invoice-booking.html) ────
    SAVE_INVOICE_BOOKING:                'save_invoice_booking',

    // ── Page 39: POS Invoice Settings (settings-invoice-pos.html) ────────────
    SAVE_INVOICE_POS:                    'save_invoice_pos',

    // ── Page 40: Membership Invoice Settings (settings-invoice-membership.html)
    SAVE_INVOICE_MEMBERSHIP:             'save_invoice_membership',

    // ── Page 41: Notifications (notifications.html) ──────────────────────────
    NOTIFICATIONS_MARK_READ:             'notifications_mark_read',
    NOTIFICATIONS_MANAGE_SETTINGS:       'notifications_manage_settings',

    // ── Page 42: Support (support.html) ──────────────────────────────────────
    SUPPORT_SUBMIT_TICKET:               'support_submit_ticket',
    SUPPORT_SUBMIT_SUGGESTION:           'support_submit_suggestion',
    SUPPORT_SUBMIT_REVIEW:               'support_submit_review',
    SUPPORT_START_CHAT:                  'support_start_chat',

    // ── Page 43: Issue History (issue-history.html) ──────────────────────────
    TICKET_SEND_REPLY:                   'ticket_send_reply',
    TICKET_CLOSE:                        'ticket_close',

    // ── Page 44: User Guide (user_guide.html) ────────────────────────────────
    // (View-only documentation manual — no granular action keys)

    // ── Page 45: Manage Add-ons (manage-addons.html) ──────────────────────────
    // Uses SUB_FEATURES.BILLING_MANAGE_ADDONS

};


// ─────────────────────────────────────────────────────────────────────────────
// SECTION 2 — SUB_FEATURES_MAP (Aligned with 29 Customer-Facing Module Rows)
// Parent-to-children mapping connecting each module in MODULES_META to its
// granular actions. Composite rows (Global Header, Company Settings, Branch
// Settings) carry optional `planFeature` & `grantKeys` metadata so each item
// enforces its own plan lock and grants both view + save keys cleanly.
// ─────────────────────────────────────────────────────────────────────────────
export const SUB_FEATURES_MAP = {

    // 1. Global Header
    [FEATURES.GLOBAL_HEADER]: [
        { key: SUB_FEATURES.BRANCH_SWITCH,            label: 'Branch Switcher', planFeature: FEATURES.BRANCH_MANAGEMENT },
        { key: SUB_FEATURES.DASHBOARD_CREATE_BOOKING, label: 'New Booking',     planFeature: FEATURES.DASHBOARD_ACCESS  }
    ],

    // 2. Dashboard
    [FEATURES.DASHBOARD_ACCESS]: [],

    // 3. Dashboard - Upcoming Appointments
    [FEATURES.DASHBOARD_UPCOMING_APPOINTMENTS]: [
        { key: SUB_FEATURES.UPCOMING_COLLECT_PAYMENT, label: 'Collect Payment' }
    ],

    // 4. Dashboard - Completed Appointments
    [FEATURES.DASHBOARD_COMPLETED_APPOINTMENTS]: [],

    // 5. Dashboard - No-Shows & Cancellations
    [FEATURES.DASHBOARD_NO_SHOWS_CANCELLATIONS]: [
        { key: SUB_FEATURES.REBOOK_BOOKING, label: 'Rebook' }
    ],

    // 6. Dashboard - Today's Revenue
    [FEATURES.DASHBOARD_TODAYS_REVENUE]: [],

    // 7. Bookings
    [FEATURES.BOOKINGS_MANAGEMENT]: [
        { key: SUB_FEATURES.CREATE_BOOKING,  label: 'Create Booking'  },
        { key: SUB_FEATURES.UPDATE_BOOKING,  label: 'Update Booking'  },
        { key: SUB_FEATURES.CANCEL_BOOKING,  label: 'Manage Booking'  },
        { key: SUB_FEATURES.COLLECT_PAYMENT, label: 'Collect Payment' },
        { key: SUB_FEATURES.BOOKING_REFUND,  label: 'Refunds'         }
    ],

    // 8. Customers
    [FEATURES.CUSTOMERS_MANAGEMENT]: [
        { key: SUB_FEATURES.CUSTOMER_CREATE, label: 'Create Customer'  },
        { key: SUB_FEATURES.CUSTOMER_EDIT,   label: 'Update Customer'  },
        { key: SUB_FEATURES.CUSTOMER_DELETE, label: 'Delete Customer'  },
        { key: SUB_FEATURES.CUSTOMER_EXPORT, label: 'Export Customers' }
    ],

    // 9. Staff
    [FEATURES.STAFF_MANAGEMENT]: [
        { key: SUB_FEATURES.CREATE_STAFF, label: 'Create Staff' },
        { key: SUB_FEATURES.UPDATE_STAFF, label: 'Update Staff' },
        { key: SUB_FEATURES.DELETE_STAFF, label: 'Delete Staff' }
    ],

    // 10. Staff Schedules
    [FEATURES.STAFF_SCHEDULES]: [
        { key: SUB_FEATURES.CREATE_STAFF_SCHEDULE, label: 'Create Schedule' },
        { key: SUB_FEATURES.EDIT_STAFF_SCHEDULE,   label: 'Update Schedule' },
        { key: SUB_FEATURES.DELETE_STAFF_SCHEDULE, label: 'Delete Schedule' }
    ],

    // 11. Services
    [FEATURES.SERVICES_MANAGEMENT]: [
        { key: SUB_FEATURES.CREATE_SERVICE,          label: 'Create Service'          },
        { key: SUB_FEATURES.UPDATE_SERVICE,          label: 'Update Service'          },
        { key: SUB_FEATURES.DELETE_SERVICE,          label: 'Delete Service'          },
        { key: SUB_FEATURES.CREATE_SERVICE_CATEGORY, label: 'Create Service Category' },
        { key: SUB_FEATURES.UPDATE_SERVICE_CATEGORY, label: 'Update Service Category' },
        { key: SUB_FEATURES.DELETE_SERVICE_CATEGORY, label: 'Delete Service Category' },
        { key: SUB_FEATURES.CREATE_PACKAGE,          label: 'Create Package'          },
        { key: SUB_FEATURES.UPDATE_PACKAGE,          label: 'Update Package'          },
        { key: SUB_FEATURES.DELETE_PACKAGE,          label: 'Delete Package'          }
    ],

    // 12. Point of Sale
    [FEATURES.POS_SYSTEM]: [
        { key: SUB_FEATURES.POS_CHECKOUT,        label: 'Collect Payment'       },
        { key: SUB_FEATURES.POS_CREATE_CUSTOMER, label: 'Create Customer (POS)' }
    ],

    // 13. Products
    [FEATURES.PRODUCT_MANAGEMENT]: [
        { key: SUB_FEATURES.CREATE_PRODUCT_CATEGORY, label: 'Create Product Category' },
        { key: SUB_FEATURES.UPDATE_PRODUCT_CATEGORY, label: 'Update Product Category' },
        { key: SUB_FEATURES.DELETE_PRODUCT_CATEGORY, label: 'Delete Product Category' },
        { key: SUB_FEATURES.CREATE_PRODUCT,          label: 'Create Product'          },
        { key: SUB_FEATURES.UPDATE_PRODUCT,          label: 'Update Product'          },
        { key: SUB_FEATURES.DELETE_PRODUCT,          label: 'Delete Product'          }
    ],

    // 14. Sales History
    [FEATURES.SALES_HISTORY]: [
        { key: SUB_FEATURES.POS_ISSUE_REFUND, label: 'Refunds'              },
        { key: SUB_FEATURES.POS_EXPORT_SALES, label: 'Export Sales History' }
    ],

    // 15. Pending Payments
    [FEATURES.PENDING_PAYMENTS]: [
        { key: SUB_FEATURES.PENDING_PAYMENTS_COLLECT, label: 'Collect Pending Payment' }
    ],

    // 16. Payments History
    [FEATURES.PAYMENTS_HISTORY]: [
        { key: SUB_FEATURES.PAYMENTS_HISTORY_EXPORT, label: 'Export Payments History' }
    ],

    // 17. Offers
    [FEATURES.MARKETING_OFFERS]: [
        { key: SUB_FEATURES.CREATE_OFFER, label: 'Create Offer' },
        { key: SUB_FEATURES.UPDATE_OFFER, label: 'Update Offer' },
        { key: SUB_FEATURES.DELETE_OFFER, label: 'Delete Offer' }
    ],

    // 18. Coupons
    [FEATURES.MARKETING_COUPONS]: [
        { key: SUB_FEATURES.CREATE_COUPON, label: 'Create Coupon' },
        { key: SUB_FEATURES.UPDATE_COUPON, label: 'Update Coupon' },
        { key: SUB_FEATURES.DELETE_COUPON, label: 'Delete Coupon' }
    ],

    // 19. Memberships
    [FEATURES.MARKETING_MEMBERSHIPS]: [
        { key: SUB_FEATURES.CREATE_MEMBERSHIP,       label: 'Create Membership Plan'    },
        { key: SUB_FEATURES.UPDATE_MEMBERSHIP,       label: 'Update Membership Plan'    },
        { key: SUB_FEATURES.DELETE_MEMBERSHIP,       label: 'Delete Membership Plan'    },
        { key: SUB_FEATURES.ASSIGN_MEMBERSHIP,       label: 'Assign Membership'         },
        { key: SUB_FEATURES.RENEW_MEMBERSHIP,        label: 'Renew Membership'          },
        { key: SUB_FEATURES.CANCEL_MEMBERSHIP,       label: 'Cancel Membership'         },
        { key: SUB_FEATURES.REFUND_MEMBERSHIP,       label: 'Process Membership Refund' },
        { key: SUB_FEATURES.EXPORT_MEMBERSHIP_USAGE, label: 'Export Usage'              }
    ],

    // 20–22. Read-Only Integrations & Overview
    [FEATURES.INTEGRATIONS_WEBSITE_BOOKING]: [],
    [FEATURES.INTEGRATIONS_WHATSAPP]: [],
    [FEATURES.ANALYTICS_OVERVIEW]: [],

    // 23. Reports
    [FEATURES.REPORTS_ACCESS]: [
        { key: SUB_FEATURES.REPORT_FINANCIAL_VIEW,         label: 'View Financial Report'         },
        { key: SUB_FEATURES.REPORT_STAFF_PERFORMANCE_VIEW, label: 'View Staff Performance Report' },
        { key: SUB_FEATURES.REPORT_BOOKINGS_VIEW,          label: 'View Bookings Report'          },
        { key: SUB_FEATURES.REPORT_CUSTOMERS_VIEW,         label: 'View Customers Report'         },
        { key: SUB_FEATURES.REPORT_PRODUCT_SALES_VIEW,     label: 'View Product Sales Report'     },
        { key: SUB_FEATURES.REPORT_DISCOUNT_USAGES_VIEW,   label: 'View Discount Usages Report'   },
        { key: SUB_FEATURES.REPORT_MEMBERSHIPS_VIEW,       label: 'View Memberships Report'       },
        { key: SUB_FEATURES.REPORT_DETAIL_EXPORT,          label: 'Export / Print Reports'        }
    ],

    // 24. Expenses
    [FEATURES.ANALYTICS_EXPENSES]: [
        { key: SUB_FEATURES.EXPENSES_CREATE, label: 'Add Expense'    },
        { key: SUB_FEATURES.EXPENSES_UPDATE, label: 'Update Expense' },
        { key: SUB_FEATURES.EXPENSES_DELETE, label: 'Delete Expense' }
    ],

    // 25. Users
    [FEATURES.USER_MANAGEMENT]: [
        { key: SUB_FEATURES.USER_CREATE, label: 'Add User'    },
        { key: SUB_FEATURES.USER_UPDATE, label: 'Update User' },
        { key: SUB_FEATURES.USER_DELETE, label: 'Delete User' }
    ],

    // 26. Roles & Permissions
    [FEATURES.ROLES_PERMISSIONS]: [
        { key: SUB_FEATURES.ROLE_CREATE, label: 'Create Role'                 },
        { key: SUB_FEATURES.ROLE_UPDATE, label: 'Update Role & Permissions'   },
        { key: SUB_FEATURES.ROLE_DELETE, label: 'Delete Role'                 }
    ],

    // 27. Billing & Subscriptions (owner decides whether to delegate to Managers)
    [FEATURES.BILLING_SUBSCRIPTION_MANAGEMENT]: [
        { key: SUB_FEATURES.BILLING_CHANGE_PLAN,         label: 'Change Plan',                        planFeature: FEATURES.BILLING_SUBSCRIPTION_MANAGEMENT },
        { key: SUB_FEATURES.BILLING_MANAGE_ADDONS,       label: 'Manage Add-ons',                     planFeature: FEATURES.MANAGE_ADDONS                   },
        { key: SUB_FEATURES.BILLING_CANCEL_SUBSCRIPTION, label: 'Cancel Subscription',                planFeature: FEATURES.BILLING_SUBSCRIPTION_MANAGEMENT },
        { key: SUB_FEATURES.BILLING_EXPORT_HISTORY,      label: 'Export Payment History & Invoices',  planFeature: FEATURES.BILLING_SUBSCRIPTION_MANAGEMENT }
    ],

    // 28. Company Settings (composite tabs: View + Save per section)
    [FEATURES.COMPANY_SETTINGS]: [
        { key: SUB_FEATURES.SAVE_BUSINESS_SETTINGS, label: 'Business Settings', planFeature: FEATURES.SETTINGS_BUSINESS, grantKeys: [FEATURES.SETTINGS_BUSINESS, SUB_FEATURES.SAVE_BUSINESS_SETTINGS] },
        { key: SUB_FEATURES.SAVE_CONTACT_SETTINGS,  label: 'Contact Settings',  planFeature: FEATURES.SETTINGS_CONTACT,  grantKeys: [FEATURES.SETTINGS_CONTACT,  SUB_FEATURES.SAVE_CONTACT_SETTINGS]  },
        { key: SUB_FEATURES.SAVE_TAX_SETTINGS,      label: 'Tax Settings',      planFeature: FEATURES.SETTINGS_TAX,      grantKeys: [FEATURES.SETTINGS_TAX,      SUB_FEATURES.SAVE_TAX_SETTINGS]      }
    ],

    // 29. Branch Settings (composite: Branch Profile CRUD & View on Advance/Pro + Settings tabs on all plans)
    [FEATURES.BRANCH_MANAGEMENT]: [
        { key: SUB_FEATURES.BRANCH_CREATE,               label: 'Add Branch',            planFeature: FEATURES.BRANCH_MANAGEMENT,      grantKeys: [FEATURES.BRANCH_MANAGEMENT,      SUB_FEATURES.BRANCH_CREATE]               },
        { key: SUB_FEATURES.BRANCH_UPDATE,               label: 'Update Branch',         planFeature: FEATURES.BRANCH_MANAGEMENT,      grantKeys: [FEATURES.BRANCH_MANAGEMENT,      SUB_FEATURES.BRANCH_UPDATE]               },
        { key: SUB_FEATURES.BRANCH_DELETE,               label: 'Delete Branch',         planFeature: FEATURES.BRANCH_MANAGEMENT,      grantKeys: [FEATURES.BRANCH_MANAGEMENT,      SUB_FEATURES.BRANCH_DELETE]               },
        { key: SUB_FEATURES.BRANCH_PROFILE_VIEW,         label: 'View Branch Profile',   planFeature: FEATURES.BRANCH_MANAGEMENT,      grantKeys: [FEATURES.BRANCH_MANAGEMENT,      SUB_FEATURES.BRANCH_PROFILE_VIEW]         },
        { key: SUB_FEATURES.SAVE_HOURS_SETTINGS,         label: 'Opening Hours',         planFeature: FEATURES.SETTINGS_HOURS,         grantKeys: [FEATURES.SETTINGS_HOURS,         SUB_FEATURES.SAVE_HOURS_SETTINGS]         },
        { key: SUB_FEATURES.SAVE_INVOICE_COMMON,         label: 'Invoice Settings',      planFeature: FEATURES.SETTINGS_INVOICE,       grantKeys: [FEATURES.SETTINGS_INVOICE,       FEATURES.SETTINGS_INVOICE_COMMON, SUB_FEATURES.SAVE_INVOICE_COMMON] },
        { key: SUB_FEATURES.SAVE_PAYMENTS_SETTINGS,      label: 'Payment Settings',      planFeature: FEATURES.SETTINGS_PAYMENTS,      grantKeys: [FEATURES.SETTINGS_PAYMENTS,      SUB_FEATURES.SAVE_PAYMENTS_SETTINGS]      },
        { key: SUB_FEATURES.SAVE_NOTIFICATIONS_SETTINGS, label: 'Notification Settings', planFeature: FEATURES.SETTINGS_NOTIFICATIONS, grantKeys: [FEATURES.SETTINGS_NOTIFICATIONS, SUB_FEATURES.SAVE_NOTIFICATIONS_SETTINGS] }
    ]

};
