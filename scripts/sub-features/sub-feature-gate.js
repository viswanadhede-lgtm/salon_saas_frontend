import { hasSubFeature } from './sub-feature-manager.js';

function applyLockState(element, allowed, ownerOnly = false) {
    const tagName = element.tagName.toLowerCase();

    // Attach click & keyboard activation interceptor once per element
    if (!element._subFeatureGateBound) {
        element._subFeatureGateBound = true;
        const blockMessage = ownerOnly
            ? 'Owner Only: Only the company owner can perform this action.'
            : 'Restricted Action: Your role does not have permission to perform this task.';
        element.addEventListener('click', (e) => {
            if (element.classList.contains('sub-feature-locked')) {
                e.preventDefault();
                e.stopPropagation();
                e.stopImmediatePropagation();
                alert(blockMessage);
            }
        }, { capture: true });

        if (!['button', 'input', 'select', 'textarea', 'a'].includes(tagName)) {
            element.addEventListener('keydown', (e) => {
                if (element.classList.contains('sub-feature-locked') && (e.key === 'Enter' || e.key === ' ')) {
                    e.preventDefault();
                    e.stopPropagation();
                    alert(blockMessage);
                }
            }, { capture: true });
        }
    }

    if (allowed) {
        if (element.classList.contains('sub-feature-locked')) {
            element.classList.remove('sub-feature-locked');
            element.removeAttribute('aria-disabled');
            element.style.opacity = '';
            element.style.cursor = '';
            if (element.dataset.subFeatureOrigPointerEvents !== undefined) {
                element.style.pointerEvents = element.dataset.subFeatureOrigPointerEvents;
            }

            if (['button', 'input', 'select', 'textarea'].includes(tagName)) {
                element.disabled = false;
            }

            if (tagName === 'a' && element.dataset.originalHref) {
                element.setAttribute('href', element.dataset.originalHref);
            }

            const badge = element.querySelector('.sub-feature-lock-badge');
            if (badge) badge.remove();
        }
    } else {
        element.classList.add('sub-feature-locked');
        element.setAttribute('aria-disabled', 'true');
        if (element.dataset.subFeatureOrigPointerEvents === undefined) {
            element.dataset.subFeatureOrigPointerEvents = element.style.pointerEvents || '';
        }
        element.style.opacity = '0.55';
        element.style.cursor = 'not-allowed';

        if (['button', 'input', 'select', 'textarea'].includes(tagName)) {
            element.disabled = true;
        }

        if (tagName === 'a') {
            if (!element.dataset.originalHref && element.hasAttribute('href')) {
                element.dataset.originalHref = element.getAttribute('href');
            }
            element.removeAttribute('href');
        }

        // Inject lock indicator if not already present (for buttons and link buttons)
        if (element.textContent.trim().length > 0 && (tagName === 'button' || (tagName === 'a' && element.classList.contains('btn-plain')))) {
            if (!element.querySelector('.sub-feature-lock-badge')) {
                const lockBadge = document.createElement('span');
                lockBadge.className = 'sub-feature-lock-badge';
                lockBadge.style.cssText = 'font-size:0.85em; opacity:0.85; margin-left:4px; pointer-events:none;';
                lockBadge.title = ownerOnly ? 'Owner Only' : 'Locked by your Role';
                lockBadge.setAttribute('aria-hidden', 'true');
                lockBadge.textContent = '🔒';
                element.appendChild(lockBadge);
            }
        }
    }

    element.setAttribute('data-sub-feature-initialized', 'true');
}

export function applySubFeatureGates() {
    const gatedElements = document.querySelectorAll('[data-sub-feature]');
    gatedElements.forEach(element => {
        if (element.classList.contains('perm-check')) return;
        const featureKey = element.getAttribute('data-sub-feature');
        if (!featureKey) return;
        const allowed = hasSubFeature(featureKey);
        applyLockState(element, allowed, false);
    });

    const ownerOnlyElements = document.querySelectorAll('[data-owner-only="true"]');
    ownerOnlyElements.forEach(element => {
        const allowed = hasSubFeature('OWNER_ONLY');
        applyLockState(element, allowed, true);
    });
}

// Auto-run when DOM is fully mapped
if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', applySubFeatureGates);
} else {
    applySubFeatureGates();
}

// Make accessible to non-module inline scripts
window.applySubFeatureGates = applySubFeatureGates;

