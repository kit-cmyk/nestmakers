import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const EXPO_PUSH_URL = 'https://exp.host/--/api/v2/push/send';

const PREF_MAP = {
  like: 'notif_new_like',
  message: 'notif_new_message',
  journey: 'notif_journey_updates',
} as const;

type PreferenceKey = keyof typeof PREF_MAP;

// Older app versions also send title, body and data. They are ignored.
interface NotificationPayload {
  recipientId: string;
  preference: PreferenceKey;
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') {
    return new Response('Method not allowed', { status: 405 });
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    return new Response('Supabase environment variables are not configured', { status: 500 });
  }

  const authClient = createClient(supabaseUrl, anonKey, {
    global: {
      headers: { Authorization: req.headers.get('Authorization') ?? '' },
    },
  });

  const {
    data: { user },
  } = await authClient.auth.getUser();

  if (!user) {
    return new Response('Unauthorized', { status: 401 });
  }

  const payload = (await req.json().catch(() => null)) as NotificationPayload | null;
  if (typeof payload?.recipientId !== 'string' || typeof payload.preference !== 'string') {
    return new Response('Missing required fields', { status: 400 });
  }

  const { recipientId, preference } = payload;
  if (!Object.hasOwn(PREF_MAP, preference)) {
    return new Response('Unsupported preference type', { status: 400 });
  }
  const preferenceColumn = PREF_MAP[preference];

  const admin = createClient(supabaseUrl, serviceRoleKey);

  // matches stores the smaller id first (see handle_mutual_like)
  const [user1Id, user2Id] = [user.id, recipientId].sort();
  const { data: relationship } = preference === 'like'
    ? await admin.from('likes').select('id').eq('from_user_id', user.id).eq('to_user_id', recipientId).maybeSingle()
    : await admin.from('matches').select('id').eq('user1_id', user1Id).eq('user2_id', user2Id).maybeSingle();

  if (!relationship) {
    return new Response('Forbidden', { status: 403 });
  }

  const { data: profile, error } = await admin
    .from('profiles')
    .select('push_token, notif_push_enabled, notif_new_like, notif_new_message, notif_journey_updates')
    .eq('id', recipientId)
    .single();

  if (error) {
    return new Response(error.message, { status: 400 });
  }

  if (!profile?.push_token || profile.notif_push_enabled === false || profile[preferenceColumn] === false) {
    return new Response(JSON.stringify({ skipped: true }), {
      headers: { 'Content-Type': 'application/json' },
    });
  }

  let title = 'Someone liked your profile';
  let body = 'Open Kindred to see who.';
  if (preference === 'message') {
    const { data: sender } = await admin
      .from('profiles')
      .select('first_name, display_name, is_anonymous')
      .eq('id', user.id)
      .single();
    const name = sender?.is_anonymous === false ? sender.first_name : sender?.display_name;
    const cleanName = [...(name ?? '').replace(/\s+/g, ' ').trim()].slice(0, 40).join('');
    title = `Message from ${cleanName || 'Someone'}`;
    body = 'Tap to read and reply.';
  } else if (preference === 'journey') {
    title = 'Journey confirmation received';
    body = 'A match confirmed a journey milestone. Open Kindred to confirm your side.';
  }

  const expoResponse = await fetch(EXPO_PUSH_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      to: profile.push_token,
      sound: 'default',
      title,
      body,
      data: { type: preference },
    }),
  });

  if (!expoResponse.ok) {
    return new Response(await expoResponse.text(), { status: 502 });
  }

  return new Response(JSON.stringify({ ok: true }), {
    headers: { 'Content-Type': 'application/json' },
  });
});
