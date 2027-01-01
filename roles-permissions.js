/**
 * roles-permissions.js
 * Dynamically generates the UI from Feature & Sub-Feature Registries.
 * All role CRUD operations use direct Supabase queries.
 */

import { supabase } from './lib/supabase.js';
import { FEATURES, MODULES_META } from './config/feature-registry.js';
import { SUB_FEATURES, SUB_FEATURES_MAP } from './config/sub-feature-registry.js';

// ─── Helpers ──────────────────────────────────────────────────────────────────
function getCompanyId() {
    try {
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        return ctx.company?.id || localStorage.getItem('company_id') || null;
    } catch { return localStorage.getItem('company_id') || null; }
}

function getBranchId() {
    return localStorage.getItem('active_branch_id') || null;
}

/**
 * Returns the list of features the salon's subscription plan allows.
 * Reads from planFeatures cache (`planFeatures.features`), NOT the user's own role permissions,
 * so authorized non-Owners editing roles never see ungranted modules falsely marked "Plan Locked".
 */
function getSubscriptionFeatures() {
    try {
        const planFeaturesRaw = JSON.parse(localStorage.getItem('planFeatures') || 'null');
        const list = Array.isArray(planFeaturesRaw?.features) ? planFeaturesRaw.features : planFeaturesRaw;
        if (Array.isArray(list) && list.length > 0) {
            // Planned add-on preview pages remain viewable across active plans (matches plan-features-manager.js)
            return [...new Set([...list, FEATURES.INTEGRATIONS_WEBSITE_BOOKING, FEATURES.INTEGRATIONS_WHATSAPP])];
        }
    } catch { /* fall through */ }
    // Fallback: allow all features
    return Object.values(FEATURES);
}

// ─── Live State ───────────────────────────────────────────────────────────────
let rolesData    = [];
let activeRoleId = null;
let editingRoleId = null;

// ─── DOM Refs ─────────────────────────────────────────────────────────────────
const rolesList           = document.getElementById('rolesList');
const roleCountBadge      = document.getElementById('roleCountBadge');
const selectedRoleTitle   = document.getElementById('selectedRoleTitle');
const selectedRoleDesc    = document.getElementById('selectedRoleDesc');
const ownerBadgeWrapper   = document.getElementById('ownerBadgeWrapper');
const roleActionsWrapper  = document.getElementById('roleActionsWrapper');
const permMatrixBody      = document.getElementById('permissionsMatrixBody');

const btnAddRole          = document.getElementById('btnAddRole');
const btnEditRole         = document.getElementById('btnEditRole');
const btnDeleteRole       = document.getElementById('btnDeleteRole');

const roleModalOverlay    = document.getElementById('roleModalOverlay');
const roleModalTitle      = document.getElementById('roleModalTitle');
const roleNameInput       = document.getElementById('roleNameInput');
const roleDescInput       = document.getElementById('roleDescInput');
const modalPermBody       = document.getElementById('modalPermissionsBody');
const btnCloseRoleModal   = document.getElementById('btnCloseRoleModal');
const btnCancelRoleModal  = document.getElementById('btnCancelRoleModal');
const btnSaveRole         = document.getElementById('btnSaveRole');

const confirmDeleteOverlay  = document.getElementById('confirmDeleteOverlay');
const deleteRoleNameDisplay = document.getElementById('deleteRoleNameDisplay');
const btnCloseConfirmDelete = document.getElementById('btnCloseConfirmDelete');
const btnCancelDelete       = document.getElementById('btnCancelDelete');
const btnConfirmDelete      = document.getElementById('btnConfirmDelete');

const btnSavePerms = document.getElementById('btnSavePermsHeader');

// ─── Init ─────────────────────────────────────────────────────────────────────
async function init() {
    bindEvents();
    await fetchRoles();
}

// ─── Fetch Roles & Staff (READ via Supabase) ──────────────────────────────────
async function fetchRoles() {
    setPageLoading(true);

    try {
        const companyId = getCompanyId();
        const branchId  = getBranchId();

        // Fetch roles, their permissions, and users in parallel
        const [rolesRes, permsRes, usersRes] = await Promise.all([
            supabase.schema('shared')
                .from('roles')
                .select('*')
                .eq('company_id', companyId)
                .neq('status', 'deleted')
                .order('created_at', { ascending: true }),
            supabase.schema('shared')
                .from('role_permissions')
                .select('role_id, permission_key')
                .eq('company_id', companyId)
                .eq('status', 'active'),
            supabase.schema('shared')
                .from('users')
                .select('user_id, role_id')
                .eq('company_id', companyId)
        ]);

        if (rolesRes.error) throw rolesRes.error;

        // Build permission_key map: { role_id -> [permission_key, ...] }
        // Supports both single-row JSON array string and legacy multi-row formats
        const permMap = {};
        (permsRes.data || []).forEach(row => {
            if (!row.role_id) return;
            if (!permMap[row.role_id]) permMap[row.role_id] = [];

            if (row.permission_key) {
                const raw = String(row.permission_key).trim();
                if (raw.startsWith('[') && raw.endsWith(']')) {
                    try {
                        const parsed = JSON.parse(raw);
                        if (Array.isArray(parsed)) {
                            permMap[row.role_id].push(...parsed);
                        }
                    } catch {
                        permMap[row.role_id].push(raw);
                    }
                } else if (raw.includes(',')) {
                    permMap[row.role_id].push(...raw.split(',').map(s => s.trim()).filter(Boolean));
                } else {
                    permMap[row.role_id].push(raw);
                }
            }
        });

        // De-duplicate any keys for safety
        Object.keys(permMap).forEach(rid => {
            permMap[rid] = [...new Set(permMap[rid])];
        });

        // Build user count map: { role_id -> count }
        const userCountMap = {};
        (usersRes.data || []).forEach(u => {
            if (!u.role_id) return;
            userCountMap[u.role_id] = (userCountMap[u.role_id] || 0) + 1;
        });

        // Map to the internal rolesData shape
        rolesData = (rolesRes.data || []).map(r => ({
            id:           r.role_id,
            role_id:      r.role_id,
            name:         r.role_name,
            role_name:    r.role_name,
            description:  r.description || '',
            protected:    r.is_default === true,
            userCount:    userCountMap[r.role_id] || 0,
            permission_key: permMap[r.role_id] || []
        }));

    } catch (err) {
        console.error('Error fetching roles (Supabase):', err);
        showToast('Failed to load roles from server: ' + (err.message || ''));
        rolesData = [];
    } finally {
        if (rolesData.length > 0 && !activeRoleId) {
            const defaultRole = rolesData.find(r => r.protected) || rolesData[0];
            activeRoleId = defaultRole.role_id;
        }
        renderRolesList();
        if (activeRoleId) selectRole(activeRoleId);
        setPageLoading(false);
    }
}

function setPageLoading(loading) {
    if (rolesList) rolesList.style.opacity = loading ? '0.5' : '1';
}

// ─── Rendering ────────────────────────────────────────────────────────────────
function renderRolesList() {
    rolesList.innerHTML = '';
    roleCountBadge.textContent = rolesData.length;

    rolesData.forEach(role => {
        const roleId = role.role_id;
        const li = document.createElement('li');
        li.className = 'role-list-item' + (roleId === activeRoleId ? ' active' : '');
        li.dataset.roleId = roleId;

        li.innerHTML = `
            <div style="flex:1; min-width:0;">
                <div class="role-name">${escHtml(role.name)}</div>
                <div class="role-meta">${role.userCount} user${role.userCount !== 1 ? 's' : ''}</div>
            </div>
            ${!role.protected ? `
            <div class="role-item-actions">
                <button class="role-item-action-btn" title="Edit role" data-action="edit" data-role="${roleId}" data-sub-feature="role_update">
                    <i data-feather="edit-2" style="width:14px;height:14px;"></i>
                </button>
                <button class="role-item-action-btn danger" title="Delete role" data-action="delete" data-role="${roleId}" data-sub-feature="role_delete">
                    <i data-feather="trash-2" style="width:14px;height:14px;"></i>
                </button>
            </div>` : ''}
        `;

        li.addEventListener('click', (e) => {
            if (e.target.closest('[data-action]')) return;
            selectRole(roleId);
        });

        rolesList.appendChild(li);
    });

    if (window.feather) feather.replace();

    if (window.applySubFeatureGates) {
        window.applySubFeatureGates();
    }
}

function selectRole(roleId) {
    activeRoleId = roleId;
    const role = rolesData.find(r => r.role_id === roleId);
    if (!role) return;

    document.querySelectorAll('.role-list-item').forEach(el => {
        el.classList.toggle('active', el.dataset.roleId === roleId);
    });

    selectedRoleTitle.textContent = role.name;
    selectedRoleDesc.textContent  = role.description || '';
    btnSavePerms.style.display    = 'none';

    if (role.protected) {
        ownerBadgeWrapper.style.display  = 'block';
        roleActionsWrapper.style.display = 'none';
    } else {
        ownerBadgeWrapper.style.display  = 'none';
        roleActionsWrapper.style.display = 'flex';
    }

    renderPermissionsMatrix(role, permMatrixBody, false);
}

/**
 * Dynamically draws the permissions table rows from MODULES_META → SUB_FEATURES_MAP.
 * Used for both the main page matrix and the Add/Edit Role modal.
 */
function renderPermissionsMatrix(role, containerEl, isModal) {
    containerEl.innerHTML = '';
    const subscriptionFeatures = getSubscriptionFeatures();
    const isOwner  = role && role.protected;
    const roleKeys = role ? (role.permission_key || []) : [];

    MODULES_META.forEach(mod => {
        const featureKey    = mod.key;
        const childSubFeats = SUB_FEATURES_MAP[featureKey] || [];
        const isGroup       = Boolean(mod.isGroup);

        // Determine per-child and row-level subscription plan availability
        const isChildPlanUnlocked = (subf) => {
            const targetFeat = subf.planFeature || featureKey;
            return subscriptionFeatures.includes(targetFeat);
        };

        const salonOwns = isGroup
            ? childSubFeats.some(isChildPlanUnlocked)
            : subscriptionFeatures.includes(featureKey);

        // Treat Owner (protected role) or 'ALL' key as universal access across plan-unlocked items
        const hasUniversal = Boolean(isOwner || roleKeys.includes('ALL'));
        const isChildGranted = (subf) => (
            hasUniversal || roleKeys.includes(subf.key)
        );

        const unlockedChildren = childSubFeats.filter(isChildPlanUnlocked);
        const allUnlockedChildrenGranted = unlockedChildren.length > 0 && unlockedChildren.every(isChildGranted);
        const hasFeature = salonOwns && (
            hasUniversal || (
                childSubFeats.length === 0
                    ? roleKeys.includes(featureKey)
                    : allUnlockedChildrenGranted
            )
        );
        const disabledAttr = (isOwner || !salonOwns) ? 'disabled' : '';

        const tr = document.createElement('tr');

        // Column 1 — Module label
        let cells = `
            <td>
                <span class="module-icon ${!salonOwns ? 'text-muted' : ''}" style="${!salonOwns ? 'opacity:0.6;' : ''}">
                    <i data-feather="${mod.icon}" style="width:15px;height:15px;"></i>
                    ${escHtml(mod.label)}
                    ${!salonOwns ? '<span style="font-size:0.65rem;background:#fee2e2;color:#ef4444;padding:2px 6px;border-radius:10px;margin-left:8px;">Plan Locked</span>' : ''}
                </span>
            </td>
        `;

        // Column 2 — Feature access checkbox
        cells += `
            <td class="perm-cell" style="vertical-align:top;padding-top:14px;">
                <input type="checkbox" class="perm-check feature-check"
                    data-feature="${featureKey}"
                    data-group-only="${isGroup ? 'true' : 'false'}"
                    ${hasFeature ? 'checked' : ''}
                    ${disabledAttr}>
            </td>
        `;

        // Column 3 — Sub-feature checkboxes (use data-perm-key so sub-feature-gate.js never locks role-editor checkboxes!)
        let subHtml = '';
        if (childSubFeats.length === 0) {
            subHtml = `<span style="font-size:0.8rem;color:#94a3b8;font-style:italic;">No Granular Access</span>`;
        } else {
            childSubFeats.forEach(subf => {
                const childOwns  = isChildPlanUnlocked(subf);
                const subDisabled = (isOwner || !childOwns) ? 'disabled' : '';
                const hasSub     = childOwns && isChildGranted(subf);
                const grantAttr  = Array.isArray(subf.grantKeys) && subf.grantKeys.length
                    ? `data-grant-keys="${subf.grantKeys.join(',')}"`
                    : '';
                subHtml += `
                    <label style="display:flex;align-items:center;gap:6px;font-size:0.8rem;color:#475569;cursor:${subDisabled ? 'not-allowed' : 'pointer'};opacity:${!childOwns ? '0.5' : '1'};">
                        <input type="checkbox" class="perm-check sub-feature-check"
                            data-perm-key="${subf.key}"
                            data-parent="${featureKey}"
                            ${grantAttr}
                            ${hasSub ? 'checked' : ''}
                            ${subDisabled}
                            style="width:16px;height:16px;">
                        ${escHtml(subf.label)}${!childOwns ? ' <span style="font-size:0.65rem;background:#fee2e2;color:#ef4444;padding:1px 5px;border-radius:8px;margin-left:4px;">Plan Locked</span>' : ''}
                    </label>
                `;
            });
        }

        cells += `
            <td style="vertical-align:top;padding:14px 16px;">
                <div style="display:flex;flex-wrap:wrap;gap:16px;">${subHtml}</div>
            </td>
        `;

        tr.innerHTML = cells;
        containerEl.appendChild(tr);

        // Cascade logic: feature ↔ sub-feature toggling
        if (!isOwner && salonOwns) {
            const masterCheck = tr.querySelector('.feature-check');
            const subChecks   = Array.from(tr.querySelectorAll('.sub-feature-check')).filter(cb => !cb.disabled);

            masterCheck.addEventListener('change', () => {
                if (!isModal) btnSavePerms.style.display = 'flex';
                subChecks.forEach(cb => { cb.checked = masterCheck.checked; });
            });

            subChecks.forEach(cb => {
                cb.addEventListener('change', () => {
                    if (!isModal) btnSavePerms.style.display = 'flex';
                    masterCheck.checked = subChecks.length > 0 && subChecks.every(x => x.checked);
                });
            });
        }
    });

    if (window.feather) feather.replace();
}

// ─── Events ───────────────────────────────────────────────────────────────────
function bindEvents() {
    rolesList.addEventListener('click', (e) => {
        const btn = e.target.closest('[data-action]');
        if (!btn) return;
        const roleId = btn.dataset.role;
        if (btn.dataset.action === 'edit')   openEditRoleModal(roleId);
        if (btn.dataset.action === 'delete') openDeleteConfirm(roleId);
    });

    btnEditRole.addEventListener('click',   () => openEditRoleModal(activeRoleId));
    btnDeleteRole.addEventListener('click', () => openDeleteConfirm(activeRoleId));
    btnAddRole.addEventListener('click',    openAddRoleModal);

    btnCloseRoleModal.addEventListener('click',  closeRoleModal);
    btnCancelRoleModal.addEventListener('click', closeRoleModal);
    roleModalOverlay.addEventListener('click',   (e) => { if (e.target === roleModalOverlay) closeRoleModal(); });

    btnSaveRole.addEventListener('click', saveRole);

    btnCloseConfirmDelete.addEventListener('click', closeDeleteConfirm);
    btnCancelDelete.addEventListener('click',       closeDeleteConfirm);
    confirmDeleteOverlay.addEventListener('click',  (e) => { if (e.target === confirmDeleteOverlay) closeDeleteConfirm(); });
    btnConfirmDelete.addEventListener('click',      confirmDelete);

    btnSavePerms.addEventListener('click', saveInlinePerms);
}

// ─── Add / Edit Role Modal ─────────────────────────────────────────────────────
function openAddRoleModal() {
    editingRoleId = null;
    roleModalTitle.textContent = 'Add Role';
    roleNameInput.value = '';
    roleDescInput.value = '';
    renderPermissionsMatrix(null, modalPermBody, true);
    roleModalOverlay.classList.add('active');
}

function openEditRoleModal(roleId) {
    const role = rolesData.find(r => r.role_id === roleId);
    if (!role || role.protected) return;

    editingRoleId = roleId;
    roleModalTitle.textContent = 'Edit Role';
    roleNameInput.value = role.name;
    roleDescInput.value = role.description || '';
    renderPermissionsMatrix(role, modalPermBody, true);
    roleModalOverlay.classList.add('active');
}

function closeRoleModal() {
    roleModalOverlay.classList.remove('active');
}

// ─── Save Role (CREATE / UPDATE) via Supabase ─────────────────────────────────
async function saveRole() {
    const name = roleNameInput.value.trim();
    if (!name) {
        roleNameInput.style.borderColor = '#ef4444';
        roleNameInput.focus();
        return;
    }
    roleNameInput.style.borderColor = '';

    const desc           = roleDescInput.value.trim() || `${name} role`;
    const permission_key = collectPermissionsFromContainer(modalPermBody);
    const isEdit         = !!editingRoleId;
    const companyId      = getCompanyId();
    const branchId       = getBranchId();
    const now            = new Date().toISOString();

    const originalText = btnSaveRole.textContent;
    btnSaveRole.textContent = 'Saving...';
    btnSaveRole.disabled    = true;

    try {
        let roleId = editingRoleId;

        if (isEdit) {
            // ── UPDATE role via stored procedure ──
            const { data: updateData, error: roleErr } = await supabase.rpc('update_role_atomic', {
                p_company_id:  companyId,
                p_role_id:     roleId,
                p_role_name:   name,
                p_description: desc
            });
            if (roleErr) throw roleErr;
            if (updateData?.success === false) throw new Error(updateData.error || 'Failed to update role');
        } else {
            // ── CREATE new role via stored procedure ──
            const { data: createData, error: roleErr } = await supabase.rpc('create_role_atomic', {
                p_company_id:  companyId,
                p_branch_id:   branchId,
                p_role_name:   name,
                p_description: desc
            });
            if (roleErr) throw roleErr;
            if (createData?.success === false) throw new Error(createData.error || 'Failed to create role');
            roleId = createData?.role_id;
        }

        // ── Sync role_permissions via stored procedure ──
        await syncRolePermissions(roleId, companyId, branchId, name, permission_key);

        showToast(`Role "${name}" ${isEdit ? 'updated' : 'created'} successfully!`);
        closeRoleModal();
        if (!isEdit && roleId) activeRoleId = roleId;
        await fetchRoles();
        if (activeRoleId) selectRole(activeRoleId);

    } catch (err) {
        console.error('saveRole error:', err);
        showToast('Error saving role: ' + (err.message || 'Unknown error'));
    } finally {
        btnSaveRole.textContent = originalText;
        btnSaveRole.disabled    = false;
    }
}

// ─── Inline Permissions Save (UPDATE) via Supabase ───────────────────────────
async function saveInlinePerms() {
    const role = rolesData.find(r => r.role_id === activeRoleId);
    if (!role) return;

    const permission_key = collectPermissionsFromContainer(permMatrixBody);
    const companyId      = getCompanyId();
    const branchId       = getBranchId();
    const now            = new Date().toISOString();

    const originalText = btnSavePerms.textContent;
    btnSavePerms.textContent = 'Saving...';
    btnSavePerms.disabled    = true;

    try {
        // ── Sync role_permissions via stored procedure (also bumps role updated_at) ──
        await syncRolePermissions(activeRoleId, companyId, branchId, role.role_name, permission_key);

        btnSavePerms.style.display = 'none';
        showToast(`Permissions for "${role.name}" saved!`);
        await fetchRoles();
        selectRole(activeRoleId);

    } catch (err) {
        console.error('saveInlinePerms error:', err);
        showToast('Error saving permissions: ' + (err.message || ''));
    } finally {
        btnSavePerms.textContent = originalText;
        btnSavePerms.disabled    = false;
    }
}

/**
 * Sync role permissions via stored procedure (atomic upsert in a single DB call).
 * Replaces the previous multi-step client-side delete+insert pattern.
 */
async function syncRolePermissions(roleId, companyId, branchId, roleName, permissionKeys) {
    const { data: rpcData, error } = await supabase.rpc('save_role_permissions_atomic', {
        p_company_id:      companyId,
        p_branch_id:       branchId,
        p_role_id:         roleId,
        p_role_name:       roleName,
        p_permission_keys: permissionKeys
    });
    if (error) throw error;
    if (rpcData?.success === false) throw new Error(rpcData.error || 'Failed to save permissions');
}

// ─── Delete Role via Supabase ──────────────────────────────────────────────────
function openDeleteConfirm(roleId) {
    const role = rolesData.find(r => r.role_id === roleId);
    if (!role || role.protected) return;
    deleteRoleNameDisplay.textContent = role.name;
    btnConfirmDelete.dataset.roleId   = roleId;
    confirmDeleteOverlay.classList.add('active');
}

function closeDeleteConfirm() {
    confirmDeleteOverlay.classList.remove('active');
}

async function confirmDelete() {
    const roleId = btnConfirmDelete.dataset.roleId;
    const role   = rolesData.find(r => r.role_id === roleId);
    if (!role) return;

    const originalText = btnConfirmDelete.textContent;
    btnConfirmDelete.textContent = 'Deleting...';
    btnConfirmDelete.disabled    = true;

    try {
        const companyId = getCompanyId();

        // ── Delete role (soft-delete + cascade permissions) via stored procedure ──
        const { data: delData, error: delRoleErr } = await supabase.rpc('delete_role_atomic', {
            p_company_id: companyId,
            p_role_id:    roleId
        });
        if (delRoleErr) throw delRoleErr;
        if (delData?.success === false) throw new Error(delData.error || 'Failed to delete role');

        closeDeleteConfirm();
        showToast('Role deleted successfully.');

        // Fallback to first protected role
        const fallback = rolesData.find(r => r.protected && r.role_id !== roleId);
        if (fallback) activeRoleId = fallback.role_id;
        await fetchRoles();
        if (activeRoleId) selectRole(activeRoleId);

    } catch (err) {
        console.error('confirmDelete error:', err);
        showToast('Error deleting role: ' + (err.message || ''));
    } finally {
        btnConfirmDelete.textContent = originalText;
        btnConfirmDelete.disabled    = false;
    }
}

// ─── Collect Permissions from DOM ─────────────────────────────────────────────
function collectPermissionsFromContainer(containerEl) {
    const keys = new Set();
    containerEl.querySelectorAll('tr').forEach(tr => {
        const masterCheck = tr.querySelector('.feature-check');
        const checkedSubs = Array.from(tr.querySelectorAll('.sub-feature-check:checked'));

        checkedSubs.forEach(cb => {
            const key = cb.dataset.permKey || cb.dataset.subFeature;
            if (key) keys.add(key);
            if (cb.dataset.grantKeys) {
                cb.dataset.grantKeys.split(',').map(k => k.trim()).filter(Boolean).forEach(k => keys.add(k));
            }
        });

        // For non-group rows, keep parent page feature key whenever Access Page is checked OR any child action is granted
        if (masterCheck && masterCheck.dataset.groupOnly !== 'true' && masterCheck.dataset.feature) {
            if (masterCheck.checked || checkedSubs.length > 0) {
                keys.add(masterCheck.dataset.feature);
            }
        }
    });
    return [...keys];
}

// ─── Utility ──────────────────────────────────────────────────────────────────
function escHtml(str) {
    return String(str).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function showToast(msg) {
    const toast = document.getElementById('toastNotification');
    if (!toast) return;
    toast.textContent = msg;
    toast.classList.add('show');
    setTimeout(() => toast.classList.remove('show'), 3000);
}

// ─── Boot ─────────────────────────────────────────────────────────────────────
init();
