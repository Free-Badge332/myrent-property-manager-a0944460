CREATE OR REPLACE FUNCTION public.handle_new_user() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE requested_role text := coalesce(NEW.raw_user_meta_data->>'role','renter');
BEGIN
  IF requested_role NOT IN ('owner','renter') THEN requested_role := 'renter'; END IF;
  INSERT INTO public.profiles(id,full_name,email) VALUES(NEW.id,left(coalesce(NEW.raw_user_meta_data->>'full_name',''),100),coalesce(NEW.email,'')) ON CONFLICT(id) DO NOTHING;
  INSERT INTO public.user_roles(user_id,role) VALUES(NEW.id,requested_role::public.app_role) ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.notify(_user uuid,_title text,_body text,_link text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN IF _user IS NOT NULL THEN INSERT INTO public.notifications(user_id,title,body,link) VALUES(_user,_title,coalesce(_body,''),_link); END IF; END $$;
REVOKE ALL ON FUNCTION public.notify(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.notify(uuid,text,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.log_audit(_action text,_entity text,_entity_id text,_details jsonb) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=public AS $$
  INSERT INTO public.audit_logs(actor_id,action,entity,entity_id,details) VALUES(auth.uid(),_action,_entity,_entity_id,coalesce(_details,'{}'::jsonb));
$$;
REVOKE ALL ON FUNCTION public.log_audit(text,text,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.log_audit(text,text,text,jsonb) TO service_role;

GRANT UPDATE ON public.profiles TO authenticated;
CREATE OR REPLACE FUNCTION public.profile_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF auth.uid() IS NULL OR public.has_role(auth.uid(),'admin') THEN NEW.verified := NEW.verification_status='verified'; RETURN NEW; END IF;
  IF NEW.verification_status IS DISTINCT FROM OLD.verification_status AND NOT (NEW.verification_status='pending' AND OLD.verification_status IN ('not_verified','failed')) THEN NEW.verification_status := OLD.verification_status; END IF;
  NEW.verified := OLD.verified; NEW.account_status := OLD.account_status; NEW.email := OLD.email;
  RETURN NEW;
END $$;
CREATE TRIGGER profile_guard BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.profile_guard();

GRANT INSERT,UPDATE,DELETE ON public.listings TO authenticated;
CREATE POLICY listings_insert ON public.listings FOR INSERT TO authenticated WITH CHECK(owner_id=(select auth.uid()) AND (public.has_role((select auth.uid()),'owner') OR public.has_role((select auth.uid()),'admin')));
CREATE POLICY listings_update ON public.listings FOR UPDATE TO authenticated USING(owner_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin')) WITH CHECK(owner_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin'));
CREATE POLICY listings_delete ON public.listings FOR DELETE TO authenticated USING(owner_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin'));
CREATE OR REPLACE FUNCTION public.listing_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RETURN NEW; END IF;
  IF public.has_role(auth.uid(),'admin') THEN IF NEW.status='approved' THEN NEW.rejection_reason:=NULL; END IF; RETURN NEW; END IF;
  IF TG_OP='INSERT' THEN NEW.status:=CASE WHEN NEW.status='draft' THEN 'draft' ELSE 'pending' END; NEW.premium:=false; NEW.views:=0; NEW.rejection_reason:=NULL; NEW.change_request_pending:=false;
  ELSE
    IF NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN RAISE EXCEPTION 'Not allowed'; END IF;
    NEW.premium:=OLD.premium; NEW.views:=OLD.views; NEW.owner_verified:=OLD.owner_verified; NEW.owner_name:=OLD.owner_name; NEW.rejection_reason:=OLD.rejection_reason;
    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status NOT IN ('draft','pending','archived') THEN NEW.status:=OLD.status; END IF;
    IF OLD.status='approved' AND (NEW.title,NEW.description,NEW.price,NEW.images,NEW.category) IS DISTINCT FROM (OLD.title,OLD.description,OLD.price,OLD.images,OLD.category) THEN NEW.status:='pending'; END IF;
  END IF;
  SELECT coalesce(nullif(full_name,''),'Owner'),verified INTO NEW.owner_name,NEW.owner_verified FROM public.profiles WHERE id=auth.uid();
  RETURN NEW;
END $$;
CREATE TRIGGER listing_guard BEFORE INSERT OR UPDATE ON public.listings FOR EACH ROW EXECUTE FUNCTION public.listing_guard();

GRANT INSERT,UPDATE ON public.bookings TO authenticated;
CREATE POLICY bookings_insert ON public.bookings FOR INSERT TO authenticated WITH CHECK(renter_id=(select auth.uid()));
CREATE POLICY bookings_update ON public.bookings FOR UPDATE TO authenticated USING(renter_id=(select auth.uid()) OR owner_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin')) WITH CHECK(renter_id=(select auth.uid()) OR owner_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin'));
CREATE OR REPLACE FUNCTION public.booking_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE l public.listings;
BEGIN
  IF TG_OP='INSERT' THEN
    SELECT * INTO l FROM public.listings WHERE id=NEW.listing_id;
    IF l.id IS NULL OR l.status<>'approved' OR NOT l.available THEN RAISE EXCEPTION 'This listing is not available for booking'; END IF;
    IF l.owner_id=NEW.renter_id THEN RAISE EXCEPTION 'You cannot book your own listing'; END IF;
    IF NEW.end_date<NEW.start_date THEN RAISE EXCEPTION 'End date must be after start date'; END IF;
    IF NEW.start_date<current_date THEN RAISE EXCEPTION 'Start date cannot be in the past'; END IF;
    NEW.owner_id:=l.owner_id; NEW.status:='pending_admin_review'; NEW.owner_note:=''; NEW.admin_review_status:='pending';
    IF l.price_unit='day' THEN NEW.units:=(NEW.end_date-NEW.start_date)+1; ELSE NEW.units:=greatest(NEW.units,l.min_term); END IF;
    NEW.total:=NEW.units*l.price; NEW.base_amount:=NEW.total; NEW.duration_units:=NEW.units; NEW.duration_unit:=l.price_unit; NEW.total_amount:=NEW.total+NEW.service_fee+NEW.deposit_amount;
    SELECT coalesce(nullif(full_name,''),NEW.renter_name) INTO NEW.renter_name FROM public.profiles WHERE id=NEW.renter_id;
  ELSE
    IF auth.uid() IS NOT NULL AND NOT public.has_role(auth.uid(),'admin') THEN
      IF NEW.listing_id<>OLD.listing_id OR NEW.renter_id<>OLD.renter_id OR NEW.owner_id IS DISTINCT FROM OLD.owner_id OR NEW.total<>OLD.total OR NEW.start_date<>OLD.start_date OR NEW.end_date<>OLD.end_date THEN RAISE EXCEPTION 'Not allowed'; END IF;
      IF auth.uid()=OLD.renter_id AND auth.uid() IS DISTINCT FROM OLD.owner_id THEN
        IF NEW.status<>OLD.status AND NOT ((NEW.status='cancelled' AND OLD.status IN ('pending','pending_admin_review','pending_owner_approval','accepted_awaiting_payment','payment_submitted','payment_rejected','confirmed','approved')) OR (NEW.status='disputed' AND OLD.status IN ('active','completed','confirmed'))) THEN RAISE EXCEPTION 'Invalid renter status change'; END IF;
        NEW.owner_note:=OLD.owner_note;
      END IF;
      IF auth.uid()=OLD.owner_id AND NEW.status<>OLD.status AND NOT ((OLD.status IN ('pending','pending_owner_approval') AND NEW.status IN ('accepted_awaiting_payment','declined_by_owner','approved','declined')) OR (OLD.status='confirmed' AND NEW.status='active') OR (OLD.status='active' AND NEW.status='completed') OR (OLD.status IN ('active','completed','confirmed') AND NEW.status='disputed') OR (OLD.status IN ('confirmed','active','approved') AND NEW.status='completed')) THEN RAISE EXCEPTION 'Invalid owner status change'; END IF;
    END IF;
    IF NEW.status IN ('approved','confirmed','active') AND OLD.status NOT IN ('approved','confirmed','active') AND NEW.kind='rental' AND EXISTS(SELECT 1 FROM public.bookings b WHERE b.listing_id=NEW.listing_id AND b.id<>NEW.id AND b.kind='rental' AND b.status IN ('accepted_awaiting_payment','payment_submitted','confirmed','active','approved','completed') AND daterange(b.start_date,b.end_date,'[]')&&daterange(NEW.start_date,NEW.end_date,'[]')) THEN RAISE EXCEPTION 'These dates overlap another accepted rental for this listing'; END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER booking_guard BEFORE INSERT OR UPDATE ON public.bookings FOR EACH ROW EXECUTE FUNCTION public.booking_guard();

GRANT INSERT,UPDATE ON public.agreements TO authenticated;
CREATE POLICY agreements_insert ON public.agreements FOR INSERT TO authenticated WITH CHECK(owner_id=(select auth.uid()));
CREATE POLICY agreements_update ON public.agreements FOR UPDATE TO authenticated USING(owner_id=(select auth.uid()) OR renter_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin')) WITH CHECK(owner_id=(select auth.uid()) OR renter_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin'));
CREATE UNIQUE INDEX agreements_verification_token_idx ON public.agreements(verification_token) WHERE verification_token IS NOT NULL;
CREATE OR REPLACE FUNCTION public.agreement_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE b public.bookings;
BEGIN
  IF TG_OP='INSERT' THEN
    SELECT * INTO b FROM public.bookings WHERE id=NEW.booking_id;
    IF b.id IS NULL OR b.owner_id<>auth.uid() THEN RAISE EXCEPTION 'Not allowed'; END IF;
    IF b.status NOT IN ('accepted_awaiting_payment','payment_submitted','confirmed','active','approved','completed') THEN RAISE EXCEPTION 'Accept the request before drafting an agreement'; END IF;
    NEW.listing_id:=b.listing_id; NEW.owner_id:=b.owner_id; NEW.renter_id:=b.renter_id; NEW.status:='draft'; NEW.shared_at:=NULL; NEW.accepted_at:=NULL; NEW.verification_token:=coalesce(NEW.verification_token,gen_random_uuid()::text); RETURN NEW;
  END IF;
  NEW.updated_at:=now();
  IF NEW.booking_id<>OLD.booking_id OR NEW.owner_id<>OLD.owner_id OR NEW.renter_id<>OLD.renter_id OR NEW.listing_id<>OLD.listing_id THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF OLD.status='accepted' AND NOT public.has_role(auth.uid(),'admin') THEN RAISE EXCEPTION 'An accepted agreement cannot be changed'; END IF;
  IF auth.uid()=OLD.owner_id THEN IF NEW.status NOT IN ('draft','shared','cancelled') THEN RAISE EXCEPTION 'Only the renter can accept'; END IF; IF NEW.status='shared' AND OLD.status<>'shared' THEN NEW.shared_at:=now(); END IF; NEW.accepted_at:=OLD.accepted_at;
  ELSIF auth.uid()=OLD.renter_id THEN IF NEW.terms<>OLD.terms THEN RAISE EXCEPTION 'Renters cannot edit agreement terms'; END IF; IF NOT(OLD.status='shared' AND NEW.status='accepted') THEN RAISE EXCEPTION 'You can only accept a shared agreement'; END IF; NEW.accepted_at:=now(); NEW.shared_at:=OLD.shared_at;
  ELSIF NOT public.has_role(auth.uid(),'admin') THEN RAISE EXCEPTION 'Not allowed'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER agreement_guard BEFORE INSERT OR UPDATE ON public.agreements FOR EACH ROW EXECUTE FUNCTION public.agreement_guard();

CREATE OR REPLACE FUNCTION public.verify_agreement_public(p_id uuid) RETURNS TABLE(id uuid,status text,terms text,created_at timestamptz,shared_at timestamptz,accepted_at timestamptz,listing_title text,listing_city text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
  SELECT a.id,a.status,a.terms,a.created_at,a.shared_at,a.accepted_at,l.title,l.city FROM public.agreements a JOIN public.listings l ON l.id=a.listing_id WHERE a.id=p_id AND a.status IN ('shared','accepted') LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.verify_agreement_public(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.verify_agreement_public(uuid) TO anon,authenticated,service_role;

GRANT INSERT ON public.payments TO authenticated;
GRANT UPDATE ON public.payments TO authenticated;
CREATE POLICY payments_insert ON public.payments FOR INSERT TO authenticated WITH CHECK(owner_id=(select auth.uid()) OR renter_id=(select auth.uid()) OR public.has_role((select auth.uid()),'admin'));
CREATE POLICY payments_admin_update ON public.payments FOR UPDATE TO authenticated USING(public.has_role((select auth.uid()),'admin')) WITH CHECK(public.has_role((select auth.uid()),'admin'));
CREATE OR REPLACE FUNCTION public.payment_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE b public.bookings; r numeric;
BEGIN
  SELECT * INTO b FROM public.bookings WHERE id=NEW.booking_id;
  IF b.id IS NULL THEN RAISE EXCEPTION 'Booking not found'; END IF;
  IF auth.uid() IS NOT NULL AND NOT public.has_role(auth.uid(),'admin') AND b.owner_id<>auth.uid() AND b.renter_id<>auth.uid() THEN RAISE EXCEPTION 'Not allowed'; END IF;
  IF b.status NOT IN ('accepted_awaiting_payment','payment_submitted','payment_rejected','confirmed','active','approved','completed') THEN RAISE EXCEPTION 'Payments can only be recorded for accepted rentals'; END IF;
  SELECT commission_rate INTO r FROM public.platform_settings WHERE id=1;
  NEW.owner_id:=b.owner_id; NEW.renter_id:=b.renter_id; NEW.commission_rate:=coalesce(r,3); NEW.commission_amount:=round(NEW.amount*NEW.commission_rate/100,2); NEW.platform_commission_amount:=NEW.commission_amount; NEW.owner_payout_amount:=NEW.amount-NEW.commission_amount; NEW.recorded_by:=coalesce(auth.uid(),b.renter_id);
  RETURN NEW;
END $$;
CREATE TRIGGER payment_guard BEFORE INSERT ON public.payments FOR EACH ROW EXECUTE FUNCTION public.payment_guard();

GRANT UPDATE ON public.reviews TO authenticated;
CREATE POLICY reviews_admin_update ON public.reviews FOR UPDATE TO authenticated USING(public.has_role((select auth.uid()),'admin')) WITH CHECK(public.has_role((select auth.uid()),'admin'));
GRANT UPDATE ON public.reports TO authenticated;
CREATE POLICY reports_admin_update ON public.reports FOR UPDATE TO authenticated USING(public.has_role((select auth.uid()),'admin')) WITH CHECK(public.has_role((select auth.uid()),'admin'));
GRANT INSERT,UPDATE ON public.subscriptions TO authenticated;
CREATE POLICY subscriptions_admin_insert ON public.subscriptions FOR INSERT TO authenticated WITH CHECK(public.has_role((select auth.uid()),'admin'));
CREATE POLICY subscriptions_admin_update ON public.subscriptions FOR UPDATE TO authenticated USING(public.has_role((select auth.uid()),'admin')) WITH CHECK(public.has_role((select auth.uid()),'admin'));

REVOKE ALL ON FUNCTION public.has_role(uuid,public.app_role) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid,public.app_role) TO authenticated,service_role;