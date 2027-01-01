/**
 * Shared RBAC authorization helper for billing & subscription Edge Functions.
 * Allows either the company Owner (owner_user_id / role_name Owner) OR any
 * active company user whose role holds `'ALL'` or `requiredPermission`.
 */
export async function verifyCompanyBillingAccess(
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  supabaseAdmin: any,
  company: { company_id: string; owner_user_id?: string | null },
  authenticatedUserId: string,
  requiredPermission: string,
): Promise<boolean> {
  if (!company || !authenticatedUserId) return false;
  if (company.owner_user_id === authenticatedUserId) return true;

  const { data: userRow, error: userErr } = await supabaseAdmin
    .schema("shared")
    .from("users")
    .select("user_id, role_id, role_name, status")
    .eq("user_id", authenticatedUserId)
    .eq("company_id", company.company_id)
    .eq("status", "active")
    .maybeSingle();

  if (userErr || !userRow) return false;

  const roleName = String(userRow.role_name || "").toLowerCase().trim();
  if (roleName === "owner" || roleName === "super_admin") return true;
  if (!userRow.role_id) return false;

  const { data: permRows, error: permErr } = await supabaseAdmin
    .schema("shared")
    .from("role_permissions")
    .select("permission_key, status")
    .eq("role_id", userRow.role_id)
    .eq("company_id", company.company_id)
    .ilike("status", "active")
    .limit(1);

  if (permErr || !permRows || permRows.length === 0) return false;
  const raw = String(permRows[0].permission_key || "").trim();
  if (!raw) return false;

  let keys: string[] = [];
  if (raw.startsWith("[") && raw.endsWith("]")) {
    try {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed)) {
        keys = parsed.map((k) => String(k).trim());
      }
    } catch {
      return false;
    }
  } else {
    keys = raw.split(",").map((k) => k.trim()).filter(Boolean);
  }

  return keys.includes("ALL") || keys.includes(requiredPermission);
}
