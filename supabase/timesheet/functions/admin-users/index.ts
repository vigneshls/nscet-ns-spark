// Edge Function "admin-users" (verify_jwt = true). Creates the first admin (only while none exists),
// and lets an admin create users, reset passwords and delete users. Uses the service role key server-side.
import { createClient } from 'npm:@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { autoRefreshToken: false, persistSession: false },
});

async function callerIsAdmin(req: Request): Promise<string | null> {
  const jwt = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  if (!jwt) return null;
  const { data, error } = await admin.auth.getUser(jwt);
  if (error || !data.user) return null;
  const { data: p } = await admin.from('profiles').select('role,active').eq('id', data.user.id).maybeSingle();
  return p && p.role === 'admin' && p.active ? data.user.id : null;
}

const validEmail = (e: unknown) => typeof e === 'string' && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(e);
const validPw = (p: unknown) => typeof p === 'string' && p.length >= 8;

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);
  let b: any;
  try { b = await req.json(); } catch { return json({ error: 'Invalid JSON' }, 400); }

  try {
    if (b.action === 'bootstrap') {
      const { data: existing } = await admin.from('profiles').select('id').eq('role', 'admin').eq('active', true).limit(1);
      if (existing && existing.length) return json({ error: 'Setup already completed' }, 403);
      if (!validEmail(b.email) || !validPw(b.password)) return json({ error: 'Valid email and password (min 8 chars) required' }, 400);
      const { data, error } = await admin.auth.admin.createUser({ email: b.email, password: b.password, email_confirm: true });
      if (error) return json({ error: error.message }, 400);
      await admin.from('profiles').update({ role: 'admin', active: true, name: String(b.name || '').slice(0, 120) }).eq('id', data.user.id);
      return json({ ok: true });
    }

    const callerId = await callerIsAdmin(req);
    if (!callerId) return json({ error: 'Admin only' }, 403);

    if (b.action === 'create_user') {
      if (!validEmail(b.email) || !validPw(b.password)) return json({ error: 'Valid email and password (min 8 chars) required' }, 400);
      const { data, error } = await admin.auth.admin.createUser({ email: b.email, password: b.password, email_confirm: true });
      if (error) return json({ error: error.message }, 400);
      await admin.from('profiles').update({ active: true, role: 'faculty', name: String(b.name || '').slice(0, 120), department: String(b.department || '').slice(0, 120) }).eq('id', data.user.id);
      return json({ ok: true, id: data.user.id });
    }
    if (b.action === 'reset_password') {
      if (!validPw(b.password) || typeof b.user_id !== 'string') return json({ error: 'user_id and password (min 8 chars) required' }, 400);
      const { error } = await admin.auth.admin.updateUserById(b.user_id, { password: b.password });
      if (error) return json({ error: error.message }, 400);
      return json({ ok: true });
    }
    if (b.action === 'delete_user') {
      if (typeof b.user_id !== 'string' || b.user_id === callerId) return json({ error: 'Cannot delete this user' }, 400);
      const { error } = await admin.auth.admin.deleteUser(b.user_id);
      if (error) return json({ error: error.message }, 400);
      return json({ ok: true });
    }
    return json({ error: 'Unknown action' }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 500);
  }
});
