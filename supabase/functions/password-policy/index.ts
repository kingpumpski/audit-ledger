import { createClient } from 'npm:@supabase/supabase-js@2'
import { corsHeaders } from 'npm:@supabase/supabase-js@2/cors'

// Public endpoint: returns only the password strength rules the reset page needs to display.
const PUBLIC_FIELDS = 'min_length, require_uppercase, require_lowercase, require_number, require_special, disallow_spaces'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
  const { data } = await admin.from('password_policy').select(PUBLIC_FIELDS).eq('id', 1).single()
  return new Response(JSON.stringify(data ?? {}), { headers: { ...corsHeaders, 'Content-Type': 'application/json' } })
})
