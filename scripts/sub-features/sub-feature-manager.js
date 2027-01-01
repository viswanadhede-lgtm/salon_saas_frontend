let userSubFeatures = [];

/**
 * Initializes the user's granular sub-features directly from the secure
 * localized cache populated by the backend Global Auth Guard API sequence.
 */
export function initSubFeatures() {
    const saved = localStorage.getItem('userSubFeatures');
    try {
        userSubFeatures = saved ? JSON.parse(saved) : [];
    } catch (e) {
        userSubFeatures = [];
    }
    console.log(`[Sub-Feature Manager] Initialized tracking matrix with ${userSubFeatures.length} authenticated micro-permissions.`);
}

/**
 * Returns true if the current user is the company owner (not merely an admin role).
 */
export function isCurrentUserOwner() {
    try {
        const role = (localStorage.getItem('role_name') || '').toLowerCase();
        if (role === 'owner') return true;
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        const userRole = (ctx.user?.role_name || ctx.user?.role || '').toLowerCase();
        if (userRole === 'owner' || ctx.user?.is_owner) return true;
    } catch {}
    return false;
}

/**
 * Check if the currently logged-in user has access to a specific sub-feature string
 * (supports pipe-separated OR expressions like 'update_booking|cancel_booking', and 'OWNER_ONLY').
 * @param {string} featureKey
 * @returns {boolean} true if allowed, false if restricted.
 */
export function hasSubFeature(featureKey) {
    if (!featureKey) return true;

    const owner = isCurrentUserOwner();
    if (featureKey === 'OWNER_ONLY') {
        return owner;
    }
    if (owner) return true;

    // Universal permission bypass
    try {
        const userFeats = JSON.parse(localStorage.getItem('userFeatures') || '[]');
        if (userFeats.includes('ALL')) return true;
    } catch {}

    // Synchronize userSubFeatures cache from localStorage if empty
    if (!userSubFeatures || userSubFeatures.length === 0) {
        try {
            const saved = localStorage.getItem('userSubFeatures');
            if (saved) userSubFeatures = JSON.parse(saved);
        } catch {}
    }

    const checkSingle = (key) => {
        if (!key) return false;
        if (key === 'OWNER_ONLY') return false;
        // Header New Booking alias: allow if user has create_booking or dashboard_create_booking
        if (key === 'dashboard_create_booking') {
            return userSubFeatures.includes('create_booking') || userSubFeatures.includes('dashboard_create_booking');
        }
        return userSubFeatures.includes(key);
    };

    if (String(featureKey).includes('|')) {
        return String(featureKey).split('|').some(k => checkSingle(k.trim()));
    }

    return checkSingle(featureKey);
}

// Auto-initialize instantly. Because auth-guard makes an async call, this executes
// securely *before* the API returns. The UI starts in a perfectly hardened locked state!
// Once the auth network response completes, it manually re-calls initSubFeatures() and the UI magically unlocks.
initSubFeatures();
