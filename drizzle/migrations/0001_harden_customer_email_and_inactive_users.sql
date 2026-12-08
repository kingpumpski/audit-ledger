CREATE OR REPLACE FUNCTION public.customers_guard_email_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.email IS DISTINCT FROM OLD.email
     AND auth.role() <> 'service_role'
     AND NOT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = auth.uid() AND role = 'admin') THEN
    RAISE EXCEPTION 'Only administrators can change a customer email address';
  END IF;
  RETURN NEW;
END; $$;
REVOKE EXECUTE ON FUNCTION public.customers_guard_email_change() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_customers_guard_email ON public.customers;
CREATE TRIGGER trg_customers_guard_email BEFORE UPDATE ON public.customers
FOR EACH ROW EXECUTE FUNCTION public.customers_guard_email_change();

CREATE OR REPLACE FUNCTION public.has_any_role(_user_id uuid)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id)
     AND COALESCE((SELECT is_active FROM public.profiles WHERE id = _user_id), true)
$$;

CREATE OR REPLACE FUNCTION public.has_any_role(roles text[])
 RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = auth.uid() AND role::text = ANY(roles))
     AND COALESCE((SELECT is_active FROM public.profiles WHERE id = auth.uid()), true)
$$;

CREATE OR REPLACE FUNCTION public.has_role(role_name text)
 RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = auth.uid() AND role::text = role_name)
     AND COALESCE((SELECT is_active FROM public.profiles WHERE id = auth.uid()), true)
$$;

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $$
    SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role)
    AND COALESCE((SELECT is_active FROM public.profiles WHERE id = _user_id), true)
    AND (
      auth.uid() IS NULL OR _user_id = auth.uid()
      OR EXISTS (SELECT 1 FROM public.user_roles r WHERE r.user_id = auth.uid() AND r.role IN ('admin','auditor'))
    )
$$;