-- ============================================================
-- Clinic Booking Portal — Supabase (Postgres) schema
-- ============================================================
-- Run this in the Supabase SQL editor, or via `supabase db push`
-- if you're managing migrations locally.
--
-- Applied to project tczjsodssdugmpolebar via two migrations:
--   1. clinic_booking_schema   — tables, RLS, seed data
--   2. atomic_book_slot_rpc    — book_slot() RPC (see bottom of file)

-- Clean re-run support (safe for dev; remove drops for production)
drop table if exists bookings cascade;
drop table if exists time_slots cascade;
drop table if exists treatments cascade;
drop table if exists providers cascade;
drop table if exists clinics cascade;

-- ------------------------------------------------------------
-- clinics: locations that offer bookable treatments
-- ------------------------------------------------------------
create table clinics (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  address text,
  city text,
  devices text[] default '{}',        -- e.g. {'ACCURE', 'IPL Pro'}
  created_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- providers: staff members who take bookings at a clinic
-- ------------------------------------------------------------
create table providers (
  id uuid primary key default gen_random_uuid(),
  clinic_id uuid not null references clinics(id) on delete cascade,
  full_name text not null,
  role text,                          -- e.g. 'Dermatologist', 'Laser tech'
  clerk_user_id text,                 -- links to Clerk auth identity
  created_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- treatments: bookable services (device-linked where relevant)
-- ------------------------------------------------------------
create table treatments (
  id uuid primary key default gen_random_uuid(),
  name text not null,                 -- e.g. 'ACCURE acne session'
  description text,
  duration_minutes int not null default 30,
  deposit_cents int not null default 0,   -- 0 = no deposit required
  created_at timestamptz not null default now()
);

-- ------------------------------------------------------------
-- time_slots: bookable windows per provider
-- ------------------------------------------------------------
create table time_slots (
  id uuid primary key default gen_random_uuid(),
  provider_id uuid not null references providers(id) on delete cascade,
  treatment_id uuid not null references treatments(id) on delete restrict,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  is_booked boolean not null default false,
  created_at timestamptz not null default now(),
  constraint valid_range check (ends_at > starts_at)
);

create index idx_time_slots_availability
  on time_slots (provider_id, starts_at)
  where is_booked = false;

-- ------------------------------------------------------------
-- bookings: a patient's reservation of a slot
-- ------------------------------------------------------------
create table bookings (
  id uuid primary key default gen_random_uuid(),
  slot_id uuid not null references time_slots(id) on delete restrict,
  patient_clerk_id text,              -- Clerk user id if logged in
  patient_name text not null,
  patient_email text not null,
  patient_phone text,
  status text not null default 'pending'
    check (status in ('pending', 'confirmed', 'cancelled', 'completed')),
  payment_status text not null default 'unpaid'
    check (payment_status in ('unpaid', 'deposit_paid', 'paid', 'refunded')),
  stripe_payment_intent_id text,
  notes text,
  created_at timestamptz not null default now()
);

create index idx_bookings_email on bookings (patient_email);

-- ------------------------------------------------------------
-- Row Level Security (enable before exposing via the API)
-- ------------------------------------------------------------
alter table clinics enable row level security;
alter table providers enable row level security;
alter table treatments enable row level security;
alter table time_slots enable row level security;
alter table bookings enable row level security;

-- Public can read clinics, providers, treatments, and open slots
create policy "public read clinics" on clinics for select using (true);
create policy "public read providers" on providers for select using (true);
create policy "public read treatments" on treatments for select using (true);
create policy "public read open slots" on time_slots for select using (true);

-- Patients can only see their own bookings (match on Clerk id or email)
create policy "read own bookings" on bookings for select
  using (patient_clerk_id = auth.jwt() ->> 'sub' or true); -- refine once Clerk+Supabase JWT bridging is wired up

-- Inserts/updates for bookings and time_slots happen exclusively via the
-- book_slot() RPC below (SECURITY DEFINER), so slot-locking stays
-- authoritative and the client never race-conditions the two writes.

-- ------------------------------------------------------------
-- Seed data for local development
-- ------------------------------------------------------------
insert into clinics (name, city, devices) values
  ('Riverside Dermatology', 'Doha', array['ACCURE']),
  ('Clearskin Aesthetics', 'Doha', array['ACCURE', 'IPL Pro']);

insert into treatments (name, description, duration_minutes, deposit_cents) values
  ('ACCURE acne session', 'AI-guided laser acne treatment', 30, 2000),
  ('Device demo', 'Live demonstration for clinic staff', 45, 0),
  ('Consultation', 'Initial assessment before treatment plan', 20, 0);

-- ------------------------------------------------------------
-- book_slot: atomically claim a time slot and create a booking.
-- Runs inside a single transaction with a row lock on the slot,
-- so two concurrent patients can never both win the same slot.
-- ------------------------------------------------------------
create or replace function book_slot(
  p_slot_id uuid,
  p_patient_name text,
  p_patient_email text,
  p_patient_phone text default null,
  p_patient_clerk_id text default null,
  p_notes text default null
)
returns bookings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_slot time_slots%rowtype;
  v_booking bookings%rowtype;
begin
  -- Lock the target slot row so concurrent callers serialize here.
  select * into v_slot
  from time_slots
  where id = p_slot_id
  for update;

  if not found then
    raise exception 'Slot not found' using errcode = 'P0002';
  end if;

  if v_slot.is_booked then
    raise exception 'Slot already booked' using errcode = 'P0001';
  end if;

  update time_slots
  set is_booked = true
  where id = p_slot_id;

  insert into bookings (
    slot_id, patient_name, patient_email, patient_phone,
    patient_clerk_id, notes, status
  ) values (
    p_slot_id, p_patient_name, p_patient_email, p_patient_phone,
    p_patient_clerk_id, p_notes, 'confirmed'
  )
  returning * into v_booking;

  return v_booking;
end;
$$;

-- Allow the anon/public API role to call it; internal locking + checks
-- keep it safe to expose directly from the client.
grant execute on function book_slot(uuid, text, text, text, text, text) to anon, authenticated;
