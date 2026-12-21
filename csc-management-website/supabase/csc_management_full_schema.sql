-- =============================================================================
-- CSC MANAGEMENT — SKEMA DATABASE LENGKAP (Supabase / PostgreSQL 15)
-- File   : supabase/csc_management_full_schema.sql
-- =============================================================================
--
-- APA YANG DILAKUKAN FILE INI
--   1. Membuat/menyamakan SEMUA tabel, kolom, index, fungsi, trigger, policy RLS,
--      dan bucket storage yang dipakai kode aplikasi (app/, components/, lib/).
--   2. Model multi-season: tabel `seasons`, `season_memberships`,
--      `members.current_season_id` (+ `members.season_id` yang disinkronkan otomatis),
--      dan kolom `season_id` (FK ke seasons, ber-index) di setiap tabel operasional
--      (termasuk documents, business_partners, attendance_sessions).
--   3. Quick-setup kabinet baru (Renascent): tabel `season_setup_invites` yang HANYA
--      menyimpan hash SHA-256 token sekali pakai, plus fungsi
--      `create_season_setup_invite` (khusus service_role / SQL Editor),
--      `validate_season_setup_invite` dan `redeem_season_setup_invite`.
--   4. Seed HANYA baris season bila belum ada ('The Dormant Sparks' = active,
--      'Renascent' = planning), 6 departemen referensi, dan 1 baris admin_settings.
--      TIDAK ada seed data anggota / data pribadi.
--
-- AMAN & IDEMPOTEN
--   * Seluruh isi dibungkus BEGIN ... COMMIT (all-or-nothing): jika satu langkah
--     gagal, tidak ada perubahan yang tersimpan.
--   * Hanya CREATE ... IF NOT EXISTS, ADD COLUMN IF NOT EXISTS, CREATE OR REPLACE,
--     DROP POLICY IF EXISTS + CREATE POLICY, dan blok DO yang mengecek keberadaan objek.
--   * TIDAK ADA DROP TABLE / DROP COLUMN / TRUNCATE / DELETE data.
--   * Satu-satunya UPDATE data: mengisi season_id / current_season_id yang masih NULL
--     ke season 'Dormant Sparks' — dan HANYA jika tepat SATU season cocok
--     (nama/kabinet mengandung "dormant" + "spark"). Jika 0 atau >1 kandidat,
--     data dibiarkan NULL dan muncul RAISE NOTICE.
--   * Aman dijalankan berulang kali (sudah diuji 2x berturut-turut).
--
-- CARA MENJALANKAN
--   1. Jika project berisi data lama: BACKUP DULU (Dashboard > Database > Backups,
--      atau `pg_dump`). Jangan lewati langkah ini.
--   2. Buka Supabase Dashboard > SQL Editor > New query, tempel SELURUH isi file,
--      lalu Run. Baca pesan NOTICE di tab hasil (info backfill / langkah yang dilewati).
--   3. Buat token setup untuk Ketua Renascent (jalankan di SQL Editor, token
--      plaintext hanya ditampilkan SEKALI — kirim lewat kanal privat):
--        SELECT * FROM public.create_season_setup_invite(
--          (SELECT id FROM public.seasons WHERE cabinet_name ILIKE '%renascent%' LIMIT 1),
--          'email.ketua@contoh.ac.id', 'Nama Ketua', interval '3 days');
--      Ketua menukarkan token dengan:
--        SELECT * FROM public.redeem_season_setup_invite('<token>', 'Nama Ketua');
--      lalu login biasa: pilih periode Renascent > pilih akun > buat password.
--
-- BATASAN KEAMANAN (WAJIB DIBACA — JUJUR)
--   Aplikasi saat ini TIDAK memakai Supabase Auth. Login dilakukan di browser dengan
--   anon key: tabel `members` dibaca (termasuk password_hash SHA-256 statis-salt) lalu
--   dicocokkan di klien. Artinya database tidak tahu siapa penggunanya: auth.uid()
--   selalu NULL. Karena itu policy RLS di file ini SENGAJA permisif untuk role
--   anon/authenticated (sama dengan perilaku produksi lama) agar aplikasi tidak terkunci.
--   Filter `.eq('season_id', ...)` di kode klien BUKAN otorisasi — siapa pun yang
--   memegang anon key (ada di bundle JS publik) bisa membaca/menulis semua season.
--   Isolasi season yang nyata di sisi server MEMBUTUHKAN migrasi login ke
--   Supabase Auth (atau route server dengan service_role) lalu policy berbasis
--   auth.uid() + season_memberships. Yang SUDAH ditegakkan di server oleh file ini:
--     - Data milik season berstatus 'archived' tidak bisa di-INSERT/UPDATE/DELETE
--       (trigger csc_b_guard_archived_season), siapa pun pemanggilnya.
--     - Tabel season_setup_invites tidak bisa diakses anon/authenticated sama sekali;
--       token hanya tersimpan sebagai hash; pembuatan token khusus service_role.
--     - TRUNCATE dicabut dari anon/authenticated; DELETE pada `seasons` dicabut.
--
-- VERIFIKASI SETELAH RUN (salin & jalankan terpisah)
--   -- a) season & status
--   -- SELECT id, name, cabinet_name, status, is_active, year_start, year_end FROM public.seasons ORDER BY year_start;
--   -- b) tabel operasional yang masih punya season_id NULL (idealnya 0 semua)
--   -- SELECT 'programs' t, count(*) FROM public.programs WHERE season_id IS NULL
--   --  UNION ALL SELECT 'documents', count(*) FROM public.documents WHERE season_id IS NULL
--   --  UNION ALL SELECT 'business_partners', count(*) FROM public.business_partners WHERE season_id IS NULL
--   --  UNION ALL SELECT 'attendance_sessions', count(*) FROM public.attendance_sessions WHERE season_id IS NULL
--   --  UNION ALL SELECT 'members(current_season_id)', count(*) FROM public.members WHERE current_season_id IS NULL;
--   -- c) anggota per season (login butuh baris season_memberships aktif)
--   -- SELECT s.cabinet_name, count(sm.*) FROM public.seasons s LEFT JOIN public.season_memberships sm ON sm.season_id = s.id GROUP BY 1;
--   -- d) RLS aktif?
--   -- SELECT relname, relrowsecurity FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' ORDER BY 1;
--   -- e) bucket storage
--   -- SELECT id, public FROM storage.buckets WHERE id = 'sops';
--   -- f) undangan setup (tanpa token, hanya hash)
--   -- SELECT id, season_id, intended_chair_email, expires_at, used_at FROM public.season_setup_invites ORDER BY created_at DESC;
-- =============================================================================

BEGIN;

-- Lewati guard arsip HANYA selama transaksi migrasi ini (untuk backfill NULL season_id).
SET LOCAL csc.allow_archived_write = 'on';

-- -----------------------------------------------------------------------------
-- 0. EXTENSIONS
-- -----------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;   -- digest(), gen_random_bytes()
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions; -- dipakai default tabel lama
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 1. TABEL (CREATE IF NOT EXISTS + ADD COLUMN IF NOT EXISTS untuk DB lama)
--    Catatan: ADD COLUMN tidak memakai NOT NULL/UNIQUE agar aman untuk tabel berisi data.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.seasons (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  cabinet_name TEXT NOT NULL,
  motto TEXT,
  year_start INTEGER NOT NULL,
  year_end INTEGER NOT NULL,
  theme_color TEXT DEFAULT '#991b1b',
  logo_url TEXT,
  is_active BOOLEAN DEFAULT false,
  status TEXT DEFAULT 'planning',
  feature_flags JSONB DEFAULT '{"counseling": true, "advocacy": true, "kpi": true, "logbook": true, "finance": true, "mitra_portal": true, "content_request": true, "pr_request": true, "operating_systems": true, "sop_ai": true}'::jsonb,
  start_date DATE,
  end_date DATE,
  archived_at TIMESTAMPTZ,
  dormant_at TIMESTAMPTZ,
  renascent_at TIMESTAMPTZ,
  setup_completed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS cabinet_name TEXT;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS motto TEXT;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS year_start INTEGER;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS year_end INTEGER;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS theme_color TEXT DEFAULT '#991b1b';
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS logo_url TEXT;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT false;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'planning';
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS feature_flags JSONB DEFAULT '{"counseling": true, "advocacy": true, "kpi": true, "logbook": true, "finance": true, "mitra_portal": true, "content_request": true, "pr_request": true, "operating_systems": true, "sop_ai": true}'::jsonb;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS start_date DATE;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS end_date DATE;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS archived_at TIMESTAMPTZ;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS dormant_at TIMESTAMPTZ;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS renascent_at TIMESTAMPTZ;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS setup_completed_at TIMESTAMPTZ;
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.seasons ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.departments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL UNIQUE,
  slug TEXT NOT NULL UNIQUE,
  description TEXT,
  season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.departments ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.departments ADD COLUMN IF NOT EXISTS slug TEXT;
ALTER TABLE public.departments ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.departments ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL;
ALTER TABLE public.departments ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.members (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  auth_user_id UUID,
  full_name TEXT NOT NULL,
  nim TEXT,
  email TEXT,
  phone TEXT,
  whatsapp TEXT,
  photo_url TEXT,
  department TEXT,
  role TEXT NOT NULL DEFAULT 'Staff',
  position TEXT,
  mou_link TEXT,
  is_active BOOLEAN DEFAULT true,
  joined_at DATE DEFAULT CURRENT_DATE,
  password_hash TEXT,
  has_set_password BOOLEAN DEFAULT false,
  kas_monthly_amount DECIMAL(15,2) DEFAULT 25000,
  current_season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL,
  season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS auth_user_id UUID;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS full_name TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS nim TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS email TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS phone TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS whatsapp TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS photo_url TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS department TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS role TEXT DEFAULT 'Staff';
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS position TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS mou_link TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS joined_at DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS password_hash TEXT;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS has_set_password BOOLEAN DEFAULT false;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS kas_monthly_amount DECIMAL(15,2) DEFAULT 25000;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS current_season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE SET NULL;
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.members ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.season_memberships (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_id UUID NOT NULL REFERENCES public.seasons(id) ON DELETE CASCADE,
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  department TEXT,
  role TEXT NOT NULL DEFAULT 'Staff',
  position TEXT,
  is_active BOOLEAN DEFAULT true,
  joined_at DATE DEFAULT CURRENT_DATE,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE (season_id, member_id)
);
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE CASCADE;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS department TEXT;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS role TEXT DEFAULT 'Staff';
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS position TEXT;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS joined_at DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.season_memberships ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.performance_rankings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  period TEXT NOT NULL,
  score DECIMAL(5,2) NOT NULL DEFAULT 0,
  rank INTEGER,
  notes TEXT,
  evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS period TEXT;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS score DECIMAL(5,2) DEFAULT 0;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS rank INTEGER;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.performance_rankings ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.advocacy_aspirations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID REFERENCES public.members(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  description TEXT NOT NULL,
  category TEXT NOT NULL CHECK (category IN ('advocacy', 'aspiration')),
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'in_review', 'approved', 'rejected', 'resolved')),
  response TEXT,
  responded_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS category TEXT CHECK (category IN ('advocacy', 'aspiration'));
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'in_review', 'approved', 'rejected', 'resolved'));
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS response TEXT;
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS responded_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.advocacy_aspirations ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.counseling_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID REFERENCES public.members(id) ON DELETE CASCADE,
  subject TEXT NOT NULL,
  description TEXT,
  preferred_date DATE,
  preferred_time TIME,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'scheduled', 'completed', 'cancelled')),
  scheduled_date DATE,
  scheduled_time TIME,
  counselor_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS subject TEXT;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS preferred_date DATE;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS preferred_time TIME;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'scheduled', 'completed', 'cancelled'));
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS scheduled_date DATE;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS scheduled_time TIME;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS counselor_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.counseling_requests ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.logbook_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  date DATE NOT NULL DEFAULT CURRENT_DATE,
  title TEXT NOT NULL,
  description TEXT NOT NULL,
  category TEXT,
  hours_spent DECIMAL(4,1),
  attachments TEXT[],
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS category TEXT;
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS hours_spent DECIMAL(4,1);
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS attachments TEXT[];
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.logbook_entries ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  description TEXT,
  event_date DATE NOT NULL,
  start_time TIME,
  end_time TIME,
  location TEXT,
  type TEXT DEFAULT 'general' CHECK (type IN ('general', 'meeting', 'training', 'social', 'other')),
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS event_date DATE;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS start_time TIME;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS end_time TIME;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS location TEXT;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS type TEXT DEFAULT 'general' CHECK (type IN ('general', 'meeting', 'training', 'social', 'other'));
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.event_attendees (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  event_id UUID NOT NULL REFERENCES public.events(id) ON DELETE CASCADE,
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  status TEXT DEFAULT 'registered' CHECK (status IN ('registered', 'present', 'absent', 'excused')),
  check_in_time TIMESTAMPTZ,
  notes TEXT,
  UNIQUE (event_id, member_id)
);
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS event_id UUID REFERENCES public.events(id) ON DELETE CASCADE;
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'registered' CHECK (status IN ('registered', 'present', 'absent', 'excused'));
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS check_in_time TIMESTAMPTZ;
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.event_attendees ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.programs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  description TEXT,
  objectives TEXT,
  start_date DATE,
  end_date DATE,
  status TEXT DEFAULT 'planned' CHECK (status IN ('planned', 'in_progress', 'completed', 'cancelled')),
  budget DECIMAL(15,2) DEFAULT 0,
  department_id UUID REFERENCES public.departments(id),
  pic_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  completion_percentage INTEGER DEFAULT 0,
  sop_sent BOOLEAN DEFAULT false,
  program_type TEXT DEFAULT 'internal',
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS objectives TEXT;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS start_date DATE;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS end_date DATE;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'planned' CHECK (status IN ('planned', 'in_progress', 'completed', 'cancelled'));
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS budget DECIMAL(15,2) DEFAULT 0;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS department_id UUID REFERENCES public.departments(id);
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS pic_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS completion_percentage INTEGER DEFAULT 0;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS sop_sent BOOLEAN DEFAULT false;
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS program_type TEXT DEFAULT 'internal';
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.programs ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.program_kpis (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  program_id UUID NOT NULL REFERENCES public.programs(id) ON DELETE CASCADE,
  indicator TEXT NOT NULL,
  target_value DECIMAL(10,2) NOT NULL,
  current_value DECIMAL(10,2) DEFAULT 0,
  unit TEXT,
  weight DECIMAL(5,2) DEFAULT 1,
  status TEXT DEFAULT 'on_track' CHECK (status IN ('on_track', 'at_risk', 'behind', 'completed')),
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE CASCADE;
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS indicator TEXT;
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS target_value DECIMAL(10,2);
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS current_value DECIMAL(10,2) DEFAULT 0;
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS unit TEXT;
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS weight DECIMAL(5,2) DEFAULT 1;
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'on_track' CHECK (status IN ('on_track', 'at_risk', 'behind', 'completed'));
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.program_evaluations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  program_id UUID NOT NULL REFERENCES public.programs(id) ON DELETE CASCADE,
  evaluation_date DATE DEFAULT CURRENT_DATE,
  summary TEXT NOT NULL,
  strengths TEXT,
  weaknesses TEXT,
  recommendations TEXT,
  overall_score DECIMAL(5,2),
  evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE CASCADE;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS evaluation_date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS summary TEXT;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS strengths TEXT;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS weaknesses TEXT;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS recommendations TEXT;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS overall_score DECIMAL(5,2);
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.program_evaluations ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.program_partners (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  program_id UUID NOT NULL REFERENCES public.programs(id) ON DELETE CASCADE,
  partner_name TEXT NOT NULL,
  contact_person TEXT,
  contact_email TEXT,
  contact_phone TEXT,
  role_description TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE CASCADE;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS partner_name TEXT;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS contact_person TEXT;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS contact_email TEXT;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS contact_phone TEXT;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS role_description TEXT;
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.program_partners ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.sop_guides (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  department_id UUID NOT NULL REFERENCES public.departments(id),
  title TEXT NOT NULL,
  content TEXT NOT NULL,
  version TEXT DEFAULT '1.0',
  is_active BOOLEAN DEFAULT true,
  file_url TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  updated_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS department_id UUID REFERENCES public.departments(id);
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS content TEXT;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS version TEXT DEFAULT '1.0';
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS updated_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.sop_guides ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.reimbursements (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  program_id UUID REFERENCES public.programs(id),
  title TEXT NOT NULL,
  description TEXT,
  amount DECIMAL(15,2) NOT NULL,
  reimbursed_amount DECIMAL(15,2),
  receipt_url TEXT,
  status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'paid')),
  approved_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  approved_at TIMESTAMPTZ,
  paid_at TIMESTAMPTZ,
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id);
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS amount DECIMAL(15,2);
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS reimbursed_amount DECIMAL(15,2);
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS receipt_url TEXT;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'paid'));
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS approved_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS approved_at TIMESTAMPTZ;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS paid_at TIMESTAMPTZ;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.reimbursements ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.reimbursement_attachments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  reimbursement_id UUID NOT NULL REFERENCES public.reimbursements(id) ON DELETE CASCADE,
  file_url TEXT,
  file_name TEXT,
  uploaded_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS reimbursement_id UUID REFERENCES public.reimbursements(id) ON DELETE CASCADE;
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS file_name TEXT;
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS uploaded_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.reimbursement_attachments ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.financial_transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  program_id UUID REFERENCES public.programs(id),
  type TEXT NOT NULL CHECK (type IN ('income', 'expense')),
  category TEXT,
  description TEXT NOT NULL,
  amount DECIMAL(15,2) NOT NULL,
  transaction_date DATE DEFAULT CURRENT_DATE,
  receipt_url TEXT,
  recorded_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  reimbursement_id UUID REFERENCES public.reimbursements(id) ON DELETE SET NULL,
  member_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id);
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS type TEXT CHECK (type IN ('income', 'expense'));
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS category TEXT;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS amount DECIMAL(15,2);
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS transaction_date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS receipt_url TEXT;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS recorded_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS reimbursement_id UUID REFERENCES public.reimbursements(id) ON DELETE SET NULL;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.financial_transactions ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.member_kas (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  month DATE NOT NULL,
  amount_paid DECIMAL(15,2) DEFAULT 0,
  status TEXT DEFAULT 'unpaid' CHECK (status IN ('unpaid', 'pending', 'partial', 'paid', 'rejected')),
  payment_date DATE,
  transaction_id UUID REFERENCES public.financial_transactions(id) ON DELETE SET NULL,
  receipt_url TEXT,
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS month DATE;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS amount_paid DECIMAL(15,2) DEFAULT 0;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'unpaid' CHECK (status IN ('unpaid', 'pending', 'partial', 'paid', 'rejected'));
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS payment_date DATE;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS transaction_id UUID REFERENCES public.financial_transactions(id) ON DELETE SET NULL;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS receipt_url TEXT;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.member_kas ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.business_partners (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  company_name TEXT NOT NULL,
  pengalaman_bisnis TEXT,
  lingkar_pertemanan TEXT[],
  komunitas_aktif TEXT,
  estimasi_market TEXT,
  kategori_bisnis TEXT,
  portfolio_link TEXT,
  partnership_type TEXT,
  contact_person TEXT,
  contact_email TEXT,
  contact_phone TEXT,
  website TEXT,
  description TEXT,
  status TEXT DEFAULT 'active' CHECK (status IN ('active', 'inactive', 'prospective')),
  start_date DATE,
  end_date DATE,
  notes TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS company_name TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS pengalaman_bisnis TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS lingkar_pertemanan TEXT[];
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS komunitas_aktif TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS estimasi_market TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS kategori_bisnis TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS portfolio_link TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS partnership_type TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS contact_person TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS contact_email TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS contact_phone TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS website TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'active' CHECK (status IN ('active', 'inactive', 'prospective'));
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS start_date DATE;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS end_date DATE;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.business_partners ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.content_plans (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  platform TEXT NOT NULL,
  content_type TEXT NOT NULL CHECK (content_type IN ('post', 'story', 'reel', 'article', 'video', 'other')),
  description TEXT,
  scheduled_date DATE,
  scheduled_time TIME,
  status TEXT DEFAULT 'draft' CHECK (status IN ('draft', 'in_review', 'approved', 'published', 'cancelled')),
  assigned_to UUID REFERENCES public.members(id) ON DELETE SET NULL,
  content_url TEXT,
  notes TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS platform TEXT;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS content_type TEXT CHECK (content_type IN ('post', 'story', 'reel', 'article', 'video', 'other'));
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS scheduled_date DATE;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS scheduled_time TIME;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'draft' CHECK (status IN ('draft', 'in_review', 'approved', 'published', 'cancelled'));
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS assigned_to UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS content_url TEXT;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.content_plans ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.media_partners (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  type TEXT,
  contact_person TEXT,
  contact_email TEXT,
  contact_phone TEXT,
  social_media TEXT,
  mou_link TEXT,
  status TEXT DEFAULT 'active' CHECK (status IN ('active', 'inactive')),
  notes TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS type TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS contact_person TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS contact_email TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS contact_phone TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS social_media TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS mou_link TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'active' CHECK (status IN ('active', 'inactive'));
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.media_partners ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.incoming_mails (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sender TEXT NOT NULL,
  subject TEXT NOT NULL,
  description TEXT,
  received_date DATE DEFAULT CURRENT_DATE,
  mail_type TEXT DEFAULT 'general' CHECK (mail_type IN ('general', 'invitation', 'proposal', 'official', 'other')),
  file_url TEXT,
  status TEXT DEFAULT 'unread' CHECK (status IN ('unread', 'read', 'responded', 'archived')),
  handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS sender TEXT;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS subject TEXT;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS received_date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS mail_type TEXT DEFAULT 'general' CHECK (mail_type IN ('general', 'invitation', 'proposal', 'official', 'other'));
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'unread' CHECK (status IN ('unread', 'read', 'responded', 'archived'));
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.incoming_mails ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.guest_invitations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  event_name TEXT NOT NULL,
  organizer TEXT,
  event_date DATE,
  event_location TEXT,
  description TEXT,
  invitation_status TEXT DEFAULT 'pending' CHECK (invitation_status IN ('pending', 'accepted', 'declined')),
  attendance_status TEXT DEFAULT 'pending' CHECK (attendance_status IN ('pending', 'can_attend', 'cannot_attend')),
  notes TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS event_name TEXT;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS organizer TEXT;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS event_date DATE;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS event_location TEXT;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS invitation_status TEXT DEFAULT 'pending' CHECK (invitation_status IN ('pending', 'accepted', 'declined'));
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS attendance_status TEXT DEFAULT 'pending' CHECK (attendance_status IN ('pending', 'can_attend', 'cannot_attend'));
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.guest_invitations ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.guest_invitation_pics (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  invitation_id UUID NOT NULL REFERENCES public.guest_invitations(id) ON DELETE CASCADE,
  member_id UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  is_confirmed BOOLEAN DEFAULT false,
  UNIQUE (invitation_id, member_id)
);
ALTER TABLE public.guest_invitation_pics ADD COLUMN IF NOT EXISTS invitation_id UUID REFERENCES public.guest_invitations(id) ON DELETE CASCADE;
ALTER TABLE public.guest_invitation_pics ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.guest_invitation_pics ADD COLUMN IF NOT EXISTS is_confirmed BOOLEAN DEFAULT false;
ALTER TABLE public.guest_invitation_pics ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.documents (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  document_number TEXT,
  title TEXT NOT NULL,
  type TEXT NOT NULL CHECK (type IN ('incoming', 'outgoing')),
  category TEXT,
  description TEXT,
  file_url TEXT,
  sender TEXT,
  recipient TEXT,
  document_date DATE DEFAULT CURRENT_DATE,
  status TEXT DEFAULT 'draft' CHECK (status IN ('draft', 'sent', 'received', 'archived')),
  handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS document_number TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS type TEXT CHECK (type IN ('incoming', 'outgoing'));
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS category TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS sender TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS recipient TEXT;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS document_date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'draft' CHECK (status IN ('draft', 'sent', 'received', 'archived'));
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.documents ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.admin_reviews (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  description TEXT,
  document_id UUID REFERENCES public.documents(id) ON DELETE SET NULL,
  program_id UUID REFERENCES public.programs(id) ON DELETE SET NULL,
  submitted_by UUID NOT NULL REFERENCES public.members(id) ON DELETE CASCADE,
  file_url TEXT,
  link_url TEXT,
  secretary_status TEXT DEFAULT 'pending' CHECK (secretary_status IN ('pending', 'approved', 'revision_needed', 'rejected')),
  secretary_reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  secretary_reviewed_at TIMESTAMPTZ,
  secretary_notes TEXT,
  admin_status TEXT DEFAULT 'pending' CHECK (admin_status IN ('pending', 'approved', 'revision_needed', 'rejected')),
  admin_reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  admin_reviewed_at TIMESTAMPTZ,
  admin_notes TEXT,
  change_description TEXT,
  revision_count INTEGER DEFAULT 0,
  doc_source TEXT DEFAULT 'standalone',
  deadline DATE,
  doc_type TEXT DEFAULT 'Proposal',
  doc_score INTEGER,
  scored_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  scored_at TIMESTAMPTZ,
  score_notes TEXT,
  reminder_emails TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS document_id UUID REFERENCES public.documents(id) ON DELETE SET NULL;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE SET NULL;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS submitted_by UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS link_url TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS secretary_status TEXT DEFAULT 'pending' CHECK (secretary_status IN ('pending', 'approved', 'revision_needed', 'rejected'));
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS secretary_reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS secretary_reviewed_at TIMESTAMPTZ;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS secretary_notes TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS admin_status TEXT DEFAULT 'pending' CHECK (admin_status IN ('pending', 'approved', 'revision_needed', 'rejected'));
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS admin_reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS admin_reviewed_at TIMESTAMPTZ;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS admin_notes TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS change_description TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS revision_count INTEGER DEFAULT 0;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS doc_source TEXT DEFAULT 'standalone';
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS deadline DATE;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS doc_type TEXT DEFAULT 'Proposal';
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS doc_score INTEGER;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS scored_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS scored_at TIMESTAMPTZ;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS score_notes TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS reminder_emails TEXT;
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_reviews ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.admin_revision_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  review_id UUID NOT NULL REFERENCES public.admin_reviews(id) ON DELETE CASCADE,
  revision_number INTEGER NOT NULL DEFAULT 1,
  revised_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  revision_notes TEXT,
  status_before TEXT,
  status_after TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS review_id UUID REFERENCES public.admin_reviews(id) ON DELETE CASCADE;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS revision_number INTEGER DEFAULT 1;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS revised_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS revision_notes TEXT;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS status_before TEXT;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS status_after TEXT;
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_revision_logs ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.admin_notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  review_id UUID REFERENCES public.admin_reviews(id) ON DELETE CASCADE,
  recipient_email TEXT NOT NULL,
  recipient_name TEXT,
  notification_type TEXT NOT NULL DEFAULT 'deadline_reminder',
  subject TEXT NOT NULL,
  body TEXT,
  days_before_deadline INTEGER,
  sent_at TIMESTAMPTZ DEFAULT NOW(),
  status TEXT DEFAULT 'sent'
);
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS review_id UUID REFERENCES public.admin_reviews(id) ON DELETE CASCADE;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS recipient_email TEXT;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS recipient_name TEXT;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS notification_type TEXT DEFAULT 'deadline_reminder';
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS subject TEXT;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS body TEXT;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS days_before_deadline INTEGER;
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS sent_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'sent';
ALTER TABLE public.admin_notifications ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.admin_evaluations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  program_id UUID NOT NULL REFERENCES public.programs(id) ON DELETE CASCADE,
  score INTEGER NOT NULL DEFAULT 0,
  comments TEXT,
  evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE (program_id)
);
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE CASCADE;
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS score INTEGER DEFAULT 0;
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS comments TEXT;
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS evaluated_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.admin_evaluations ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.admin_settings (
  id INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  late_tolerance_days INTEGER DEFAULT 3,
  max_revisions INTEGER DEFAULT 5,
  target_compliance_score INTEGER DEFAULT 80,
  auto_remind_overdue BOOLEAN DEFAULT true,
  remind_days_before TEXT DEFAULT '7,3,1',
  reminder_email_to TEXT,
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS late_tolerance_days INTEGER DEFAULT 3;
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS max_revisions INTEGER DEFAULT 5;
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS target_compliance_score INTEGER DEFAULT 80;
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS auto_remind_overdue BOOLEAN DEFAULT true;
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS remind_days_before TEXT DEFAULT '7,3,1';
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS reminder_email_to TEXT;
ALTER TABLE public.admin_settings ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.document_templates (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  type TEXT NOT NULL,
  size TEXT,
  file_url TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS type TEXT;
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS size TEXT;
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS file_url TEXT;
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.document_templates ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.timeline_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  description TEXT,
  type TEXT NOT NULL DEFAULT 'meeting' CHECK (type IN ('meeting', 'activity', 'event', 'announcement')),
  event_date DATE NOT NULL DEFAULT CURRENT_DATE,
  end_date DATE,
  is_full_day BOOLEAN DEFAULT false,
  start_time TIME,
  end_time TIME,
  location TEXT,
  attendees_text TEXT,
  decisions TEXT,
  decision_link TEXT,
  notes TEXT,
  program_id UUID REFERENCES public.programs(id) ON DELETE SET NULL,
  event_id UUID REFERENCES public.events(id) ON DELETE SET NULL,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS type TEXT DEFAULT 'meeting' CHECK (type IN ('meeting', 'activity', 'event', 'announcement'));
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS event_date DATE DEFAULT CURRENT_DATE;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS end_date DATE;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS is_full_day BOOLEAN DEFAULT false;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS start_time TIME;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS end_time TIME;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS location TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS attendees_text TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS decisions TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS decision_link TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS program_id UUID REFERENCES public.programs(id) ON DELETE SET NULL;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS event_id UUID REFERENCES public.events(id) ON DELETE SET NULL;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.timeline_entries ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.content_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  requester_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  title TEXT NOT NULL,
  description TEXT,
  platform TEXT,
  content_type TEXT DEFAULT 'post' CHECK (content_type IN ('post', 'story', 'reel', 'article', 'video', 'other')),
  deadline DATE,
  status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'in_progress', 'completed', 'rejected')),
  marketing_notes TEXT,
  handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS requester_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS platform TEXT;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS content_type TEXT DEFAULT 'post' CHECK (content_type IN ('post', 'story', 'reel', 'article', 'video', 'other'));
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS deadline DATE;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'in_progress', 'completed', 'rejected'));
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS marketing_notes TEXT;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.content_requests ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.attendance_sessions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  source_type TEXT NOT NULL CHECK (source_type IN ('timeline', 'program', 'invitation', 'event')),
  source_id UUID,
  title TEXT NOT NULL,
  description TEXT,
  event_date DATE NOT NULL,
  deadline TIMESTAMPTZ,
  allow_external BOOLEAN DEFAULT false,
  qr_token TEXT,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS source_type TEXT CHECK (source_type IN ('timeline', 'program', 'invitation', 'event'));
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS source_id UUID;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS event_date DATE;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS deadline TIMESTAMPTZ;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS allow_external BOOLEAN DEFAULT false;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS qr_token TEXT;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.attendance_sessions ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.attendance_session_members (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id UUID NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  member_id UUID REFERENCES public.members(id) ON DELETE CASCADE,
  status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'present', 'absent', 'excused', 'alpa')),
  responded_at TIMESTAMPTZ,
  notes TEXT,
  role_type TEXT DEFAULT 'Peserta' CHECK (role_type IN ('Peserta', 'Panitia')),
  is_external BOOLEAN DEFAULT false,
  external_name TEXT,
  external_org TEXT,
  external_nim TEXT,
  external_faculty TEXT,
  external_major TEXT,
  external_type TEXT DEFAULT 'Eksternal',
  external_phone TEXT,
  UNIQUE (session_id, member_id)
);
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS session_id UUID REFERENCES public.attendance_sessions(id) ON DELETE CASCADE;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE CASCADE;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'present', 'absent', 'excused', 'alpa'));
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS responded_at TIMESTAMPTZ;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS role_type TEXT DEFAULT 'Peserta' CHECK (role_type IN ('Peserta', 'Panitia'));
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS is_external BOOLEAN DEFAULT false;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_name TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_org TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_nim TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_faculty TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_major TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_type TEXT DEFAULT 'Eksternal';
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS external_phone TEXT;
ALTER TABLE public.attendance_session_members ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.service_categories (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  type TEXT NOT NULL CHECK (type IN ('event_fulfilment', 'business')),
  description TEXT,
  price DECIMAL(15,2),
  price_note TEXT,
  is_active BOOLEAN DEFAULT true,
  department TEXT NOT NULL DEFAULT 'Operating',
  provider_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS name TEXT;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS type TEXT CHECK (type IN ('event_fulfilment', 'business'));
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS price DECIMAL(15,2);
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS price_note TEXT;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS department TEXT DEFAULT 'Operating';
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS provider_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS created_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.service_categories ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.external_orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tracking_code VARCHAR(20) NOT NULL UNIQUE,
  client_name VARCHAR(255) NOT NULL,
  project_title VARCHAR(255) NOT NULL,
  description TEXT,
  status VARCHAR(50) DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'on_progress', 'done', 'rejected')),
  operating_notes TEXT,
  handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  service_category_id UUID REFERENCES public.service_categories(id) ON DELETE SET NULL,
  service_type TEXT CHECK (service_type IN ('event_fulfilment', 'business')),
  client_email TEXT,
  client_phone TEXT,
  client_org TEXT,
  assigned_partner_id UUID REFERENCES public.business_partners(id) ON DELETE SET NULL,
  source TEXT DEFAULT 'internal' CHECK (source IN ('internal', 'external_form')),
  assigned_mitra_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  order_value DECIMAL(15,2),
  partner_fee DECIMAL(15,2),
  partner_status_request TEXT,
  reject_reason TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS tracking_code VARCHAR(20);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS client_name VARCHAR(255);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS project_title VARCHAR(255);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS status VARCHAR(50) DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'on_progress', 'done', 'rejected'));
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS operating_notes TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS handled_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS service_category_id UUID REFERENCES public.service_categories(id) ON DELETE SET NULL;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS service_type TEXT CHECK (service_type IN ('event_fulfilment', 'business'));
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS client_email TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS client_phone TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS client_org TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS assigned_partner_id UUID REFERENCES public.business_partners(id) ON DELETE SET NULL;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS source TEXT DEFAULT 'internal' CHECK (source IN ('internal', 'external_form'));
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS assigned_mitra_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS order_value DECIMAL(15,2);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS partner_fee DECIMAL(15,2);
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS partner_status_request TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS reject_reason TEXT;
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.external_orders ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.agent_applications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  nama TEXT NOT NULL,
  nim TEXT NOT NULL,
  fakultas TEXT NOT NULL,
  prodi TEXT NOT NULL,
  whatsapp TEXT NOT NULL,
  angkatan TEXT NOT NULL,
  domisili TEXT NOT NULL,
  pengalaman_bisnis TEXT NOT NULL,
  lingkar_pertemanan TEXT[],
  komunitas_aktif TEXT,
  estimasi_market INTEGER,
  kategori_bisnis TEXT,
  portfolio_link TEXT,
  portfolio_description TEXT,
  consent_agreed BOOLEAN NOT NULL DEFAULT false,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected', 'interview')),
  reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  reviewed_at TIMESTAMPTZ,
  review_notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS nama TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS nim TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS fakultas TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS prodi TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS whatsapp TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS angkatan TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS domisili TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS pengalaman_bisnis TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS lingkar_pertemanan TEXT[];
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS komunitas_aktif TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS estimasi_market INTEGER;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS kategori_bisnis TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS portfolio_link TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS portfolio_description TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS consent_agreed BOOLEAN DEFAULT false;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected', 'interview'));
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS reviewed_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS reviewed_at TIMESTAMPTZ;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS review_notes TEXT;
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.agent_applications ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.partner_offers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  partner_id UUID NOT NULL REFERENCES public.business_partners(id) ON DELETE CASCADE,
  order_id UUID NOT NULL REFERENCES public.external_orders(id) ON DELETE CASCADE,
  offered_price DECIMAL(15,2),
  mou_link TEXT,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected', 'completed')),
  offered_by UUID REFERENCES public.members(id) ON DELETE SET NULL,
  partner_notes TEXT,
  admin_notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS partner_id UUID REFERENCES public.business_partners(id) ON DELETE CASCADE;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS order_id UUID REFERENCES public.external_orders(id) ON DELETE CASCADE;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS offered_price DECIMAL(15,2);
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS mou_link TEXT;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected', 'completed'));
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS offered_by UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS partner_notes TEXT;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS admin_notes TEXT;
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.partner_offers ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.partner_services (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  partner_id UUID NOT NULL REFERENCES public.business_partners(id) ON DELETE CASCADE,
  service_name TEXT NOT NULL,
  description TEXT,
  price DECIMAL(15,2),
  is_active BOOLEAN DEFAULT true,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS partner_id UUID REFERENCES public.business_partners(id) ON DELETE CASCADE;
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS service_name TEXT;
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS price DECIMAL(15,2);
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.partner_services ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.broadcast_schedules (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  broadcast_date DATE NOT NULL,
  broadcast_time TEXT NOT NULL,
  title TEXT NOT NULL,
  channel TEXT NOT NULL,
  audience TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'Scheduled',
  bidang TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS broadcast_date DATE;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS broadcast_time TEXT;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS channel TEXT;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS audience TEXT;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'Scheduled';
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS bidang TEXT;
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.broadcast_schedules ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.editorial_plans (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  publish_date DATE NOT NULL,
  title TEXT NOT NULL,
  platform TEXT NOT NULL,
  content_type TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'Scripting',
  pic_id UUID REFERENCES public.members(id),
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS publish_date DATE;
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS platform TEXT;
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS content_type TEXT;
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'Scripting';
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS pic_id UUID REFERENCES public.members(id);
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.editorial_plans ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.operating_directory (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  requirement TEXT NOT NULL,
  member_id UUID NOT NULL REFERENCES public.members(id),
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.operating_directory ADD COLUMN IF NOT EXISTS requirement TEXT;
ALTER TABLE public.operating_directory ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id);
ALTER TABLE public.operating_directory ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.operating_directory ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.pr_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  requester_id UUID REFERENCES public.members(id),
  title TEXT NOT NULL,
  description TEXT,
  deadline DATE,
  status TEXT DEFAULT 'pending',
  notes TEXT,
  handled_by UUID REFERENCES public.members(id),
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS requester_id UUID REFERENCES public.members(id);
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS deadline DATE;
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending';
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS handled_by UUID REFERENCES public.members(id);
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.pr_requests ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.pr_jobdesk (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL,
  category TEXT NOT NULL,
  description TEXT,
  pic_id UUID REFERENCES public.members(id),
  deadline DATE,
  status TEXT DEFAULT 'pending',
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS title TEXT;
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS category TEXT;
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS pic_id UUID REFERENCES public.members(id);
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS deadline DATE;
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'pending';
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.pr_jobdesk ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.ai_faqs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  question TEXT NOT NULL,
  answer TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.ai_faqs ADD COLUMN IF NOT EXISTS question TEXT;
ALTER TABLE public.ai_faqs ADD COLUMN IF NOT EXISTS answer TEXT;
ALTER TABLE public.ai_faqs ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.ai_faqs ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.ai_faqs ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

CREATE TABLE IF NOT EXISTS public.sop_chatbot_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sop_id UUID NOT NULL REFERENCES public.sop_guides(id) ON DELETE CASCADE,
  member_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  query TEXT NOT NULL,
  response TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS sop_id UUID REFERENCES public.sop_guides(id) ON DELETE CASCADE;
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS query TEXT;
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS response TEXT;
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE public.sop_chatbot_logs ADD COLUMN IF NOT EXISTS season_id UUID REFERENCES public.seasons(id) ON DELETE RESTRICT;

-- Kolom alias baca-saja (kompatibilitas kode yang memakai nama lain)
-- program_kpis.target: alias baca-saja untuk target_value (lib/supabase.ts getSeasonPrograms() selects program_kpis(id, target, current))
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS "target" DECIMAL(10,2) GENERATED ALWAYS AS (target_value) STORED;
-- program_kpis.current: alias baca-saja untuk current_value (lib/supabase.ts getSeasonPrograms() selects program_kpis(id, target, current))
ALTER TABLE public.program_kpis ADD COLUMN IF NOT EXISTS "current" DECIMAL(10,2) GENERATED ALWAYS AS (current_value) STORED;
-- events.date: alias baca-saja untuk event_date (lib/supabase.ts getSeasonEvents() orders events by 'date')
ALTER TABLE public.events ADD COLUMN IF NOT EXISTS "date" DATE GENERATED ALWAYS AS (event_date) STORED;

-- auth_user_id -> auth.users (hanya jika skema auth Supabase tersedia)
DO $$
BEGIN
  IF to_regclass('auth.users') IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM pg_constraint WHERE conname = 'members_auth_user_id_fkey' AND conrelid = 'public.members'::regclass) THEN
    ALTER TABLE public.members ADD CONSTRAINT members_auth_user_id_fkey
      FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE SET NULL NOT VALID;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. CONSTRAINT nilai (superset dari nilai yang dipakai kode; NOT VALID = data lama
--    tidak divalidasi ulang, baris baru tetap diperiksa)
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  -- seasons.status: kode memakai planning/active/dormant/renascent/archived; 'setup' untuk quick-setup
  ALTER TABLE public.seasons DROP CONSTRAINT IF EXISTS seasons_status_check;
  ALTER TABLE public.seasons ADD CONSTRAINT seasons_status_check
    CHECK (status IN ('planning', 'setup', 'active', 'dormant', 'renascent', 'archived')) NOT VALID;

  ALTER TABLE public.members DROP CONSTRAINT IF EXISTS members_role_check;
  ALTER TABLE public.members ADD CONSTRAINT members_role_check
    CHECK (role IN ('BOE', 'C Level', 'Secretary', 'Staff', 'Administration', 'Business Partner', 'Manager')) NOT VALID;

  ALTER TABLE public.season_memberships DROP CONSTRAINT IF EXISTS season_memberships_role_check;
  ALTER TABLE public.season_memberships ADD CONSTRAINT season_memberships_role_check
    CHECK (role IN ('BOE', 'C Level', 'Secretary', 'Administration', 'Staff', 'Business Partner', 'Manager')) NOT VALID;

  -- season_memberships harus unik per (season, member) — dibutuhkan ON CONFLICT
  IF NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indrelid = 'public.season_memberships'::regclass AND i.indisunique
        AND (SELECT array_agg(a.attname::text ORDER BY a.attname) FROM pg_attribute a
             WHERE a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)) = ARRAY['member_id', 'season_id']) THEN
    IF EXISTS (SELECT 1 FROM public.season_memberships GROUP BY season_id, member_id HAVING count(*) > 1) THEN
      RAISE NOTICE 'season_memberships punya duplikat (season_id, member_id); unique index TIDAK dibuat — bersihkan manual.';
    ELSE
      CREATE UNIQUE INDEX season_memberships_season_member_uidx ON public.season_memberships (season_id, member_id);
    END IF;
  END IF;

  -- Maksimal satu season aktif
  IF to_regclass('public.seasons_single_active_uidx') IS NULL THEN
    IF (SELECT count(*) FROM public.seasons WHERE is_active) > 1 THEN
      RAISE NOTICE 'Lebih dari satu season is_active=true; index seasons_single_active_uidx TIDAK dibuat.';
    ELSE
      CREATE UNIQUE INDEX seasons_single_active_uidx ON public.seasons ((true)) WHERE is_active;
    END IF;
  END IF;

  -- Satu season per pasangan tahun (sama seperti migrasi lama idx_seasons_years)
  IF to_regclass('public.idx_seasons_years') IS NULL THEN
    IF EXISTS (SELECT 1 FROM public.seasons GROUP BY year_start, year_end HAVING count(*) > 1) THEN
      RAISE NOTICE 'Ada season dengan tahun ganda; index idx_seasons_years TIDAK dibuat.';
    ELSE
      CREATE UNIQUE INDEX idx_seasons_years ON public.seasons (year_start, year_end);
    END IF;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 3. INDEX
-- -----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_members_current_season_id ON public.members (current_season_id);
CREATE INDEX IF NOT EXISTS idx_members_season_id ON public.members (season_id);
CREATE INDEX IF NOT EXISTS idx_season_memberships_season ON public.season_memberships (season_id);
CREATE INDEX IF NOT EXISTS idx_season_memberships_member ON public.season_memberships (member_id);
CREATE INDEX IF NOT EXISTS idx_attendance_sessions_qr_token ON public.attendance_sessions (qr_token);
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['performance_rankings', 'advocacy_aspirations', 'counseling_requests', 'logbook_entries', 'events', 'event_attendees', 'programs', 'program_kpis', 'program_evaluations', 'program_partners', 'sop_guides', 'reimbursements', 'reimbursement_attachments', 'financial_transactions', 'member_kas', 'business_partners', 'content_plans', 'media_partners', 'incoming_mails', 'guest_invitations', 'guest_invitation_pics', 'documents', 'admin_reviews', 'admin_revision_logs', 'admin_notifications', 'admin_evaluations', 'timeline_entries', 'content_requests', 'attendance_sessions', 'attendance_session_members', 'external_orders', 'agent_applications', 'partner_offers', 'partner_services', 'broadcast_schedules', 'editorial_plans', 'operating_directory', 'pr_requests', 'pr_jobdesk', 'ai_faqs', 'sop_chatbot_logs'] LOOP
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON public.%I (season_id)', 'idx_' || t || '_season_id', t);
  END LOOP;
END $$;

-- -----------------------------------------------------------------------------
-- 4. FUNGSI & TRIGGER SEASON
-- -----------------------------------------------------------------------------
-- Season aktif (NULL jika tidak tepat satu)
CREATE OR REPLACE FUNCTION public.csc_active_season_id()
RETURNS uuid LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
  SELECT CASE WHEN count(*) = 1 THEN (array_agg(id))[1] END FROM public.seasons WHERE is_active
$$;

CREATE OR REPLACE FUNCTION public.csc_is_season_archived(p_season_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
  SELECT EXISTS (SELECT 1 FROM public.seasons WHERE id = p_season_id AND status = 'archived')
$$;

-- Isi season_id yang kosong saat INSERT. Urutan sumber:
--   (1) baris induk (TG_ARGV[0] = tabel induk, TG_ARGV[1] = kolom FK),
--   (2) season anggota pelaku (current_season_id dari created_by/member_id/dst.),
--   (3) season aktif.
CREATE OR REPLACE FUNCTION public.csc_fill_season_id()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
DECLARE
  v_season uuid;
  v_row jsonb;
  v_ref text;
  v_col text;
BEGIN
  IF NEW.season_id IS NOT NULL THEN
    RETURN NEW;
  END IF;
  v_row := to_jsonb(NEW);
  IF TG_NARGS >= 2 AND TG_ARGV[0] <> '' THEN
    v_ref := v_row ->> TG_ARGV[1];
    IF v_ref IS NOT NULL THEN
      EXECUTE format('SELECT season_id FROM public.%I WHERE id = $1', TG_ARGV[0]) INTO v_season USING v_ref::uuid;
    END IF;
  END IF;
  IF v_season IS NULL THEN
    FOREACH v_col IN ARRAY ARRAY['created_by', 'member_id', 'submitted_by', 'requester_id', 'recorded_by',
                                 'pic_id', 'evaluated_by', 'revised_by', 'assigned_to', 'handled_by'] LOOP
      v_ref := v_row ->> v_col;
      IF v_ref IS NOT NULL THEN
        SELECT m.current_season_id INTO v_season FROM public.members m WHERE m.id = v_ref::uuid;
        EXIT WHEN v_season IS NOT NULL;
      END IF;
    END LOOP;
  END IF;
  NEW.season_id := coalesce(v_season, public.csc_active_season_id());
  RETURN NEW;
END $$;

-- Tolak tulis ke data season 'archived' (bisa dilewati hanya via SET LOCAL csc.allow_archived_write='on')
CREATE OR REPLACE FUNCTION public.csc_guard_archived_season()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF coalesce(current_setting('csc.allow_archived_write', true), '') = 'on' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.season_id IS NOT NULL AND public.csc_is_season_archived(OLD.season_id) THEN
    RAISE EXCEPTION 'Season % sudah diarsipkan (read-only): % pada % ditolak', OLD.season_id, TG_OP, TG_TABLE_NAME
      USING ERRCODE = '42501';
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') AND NEW.season_id IS NOT NULL AND public.csc_is_season_archived(NEW.season_id) THEN
    RAISE EXCEPTION 'Season % sudah diarsipkan (read-only): % pada % ditolak', NEW.season_id, TG_OP, TG_TABLE_NAME
      USING ERRCODE = '42501';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('performance_rankings', NULL, NULL),
    ('advocacy_aspirations', NULL, NULL),
    ('counseling_requests', NULL, NULL),
    ('logbook_entries', NULL, NULL),
    ('events', NULL, NULL),
    ('event_attendees', 'events', 'event_id'),
    ('programs', NULL, NULL),
    ('program_kpis', 'programs', 'program_id'),
    ('program_evaluations', 'programs', 'program_id'),
    ('program_partners', 'programs', 'program_id'),
    ('sop_guides', NULL, NULL),
    ('reimbursements', NULL, NULL),
    ('reimbursement_attachments', 'reimbursements', 'reimbursement_id'),
    ('financial_transactions', NULL, NULL),
    ('member_kas', NULL, NULL),
    ('business_partners', NULL, NULL),
    ('content_plans', NULL, NULL),
    ('media_partners', NULL, NULL),
    ('incoming_mails', NULL, NULL),
    ('guest_invitations', NULL, NULL),
    ('guest_invitation_pics', 'guest_invitations', 'invitation_id'),
    ('documents', NULL, NULL),
    ('admin_reviews', NULL, NULL),
    ('admin_revision_logs', 'admin_reviews', 'review_id'),
    ('admin_notifications', 'admin_reviews', 'review_id'),
    ('admin_evaluations', 'programs', 'program_id'),
    ('timeline_entries', NULL, NULL),
    ('content_requests', NULL, NULL),
    ('attendance_sessions', NULL, NULL),
    ('attendance_session_members', 'attendance_sessions', 'session_id'),
    ('external_orders', NULL, NULL),
    ('agent_applications', NULL, NULL),
    ('partner_offers', 'external_orders', 'order_id'),
    ('partner_services', NULL, NULL),
    ('broadcast_schedules', NULL, NULL),
    ('editorial_plans', NULL, NULL),
    ('operating_directory', NULL, NULL),
    ('pr_requests', NULL, NULL),
    ('pr_jobdesk', NULL, NULL),
    ('ai_faqs', NULL, NULL),
    ('sop_chatbot_logs', NULL, NULL)
  ) AS v(tbl, parent_tbl, fk_col) LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS csc_a_fill_season_id ON public.%I', r.tbl);
    IF r.parent_tbl IS NULL THEN
      EXECUTE format('CREATE TRIGGER csc_a_fill_season_id BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.csc_fill_season_id()', r.tbl);
    ELSE
      EXECUTE format('CREATE TRIGGER csc_a_fill_season_id BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.csc_fill_season_id(%L, %L)', r.tbl, r.parent_tbl, r.fk_col);
    END IF;
    EXECUTE format('DROP TRIGGER IF EXISTS csc_b_guard_archived_season ON public.%I', r.tbl);
    EXECUTE format('CREATE TRIGGER csc_b_guard_archived_season BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.csc_guard_archived_season()', r.tbl);
  END LOOP;
END $$;

-- members.season_id <-> members.current_season_id selalu sinkron
-- (login memakai current_season_id; halaman Members memakai season_id)
CREATE OR REPLACE FUNCTION public.csc_sync_member_season()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.current_season_id := coalesce(NEW.current_season_id, NEW.season_id, public.csc_active_season_id());
    NEW.season_id := coalesce(NEW.season_id, NEW.current_season_id);
  ELSE
    IF NEW.season_id IS DISTINCT FROM OLD.season_id AND NEW.current_season_id IS NOT DISTINCT FROM OLD.current_season_id THEN
      NEW.current_season_id := NEW.season_id;
    ELSIF NEW.current_season_id IS DISTINCT FROM OLD.current_season_id AND NEW.season_id IS NOT DISTINCT FROM OLD.season_id THEN
      NEW.season_id := NEW.current_season_id;
    END IF;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS csc_sync_member_season ON public.members;
CREATE TRIGGER csc_sync_member_season BEFORE INSERT OR UPDATE ON public.members
  FOR EACH ROW EXECUTE FUNCTION public.csc_sync_member_season();

-- Anggota baru / pindah season otomatis mendapat baris season_memberships (login mewajibkannya)
CREATE OR REPLACE FUNCTION public.csc_ensure_season_membership()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF NEW.current_season_id IS NOT NULL THEN
    INSERT INTO public.season_memberships (season_id, member_id, department, role, position, is_active)
    VALUES (NEW.current_season_id, NEW.id, NEW.department,
            CASE WHEN NEW.role IN ('BOE', 'C Level', 'Secretary', 'Administration', 'Staff', 'Business Partner', 'Manager')
                 THEN NEW.role ELSE 'Staff' END,
            NEW.position, coalesce(NEW.is_active, true))
    ON CONFLICT (season_id, member_id) DO NOTHING;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS csc_ensure_season_membership ON public.members;
CREATE TRIGGER csc_ensure_season_membership AFTER INSERT OR UPDATE OF current_season_id ON public.members
  FOR EACH ROW EXECUTE FUNCTION public.csc_ensure_season_membership();

-- Hanya satu season aktif: mengaktifkan satu season otomatis menonaktifkan yang lain
-- (halaman BOE > Seasons mengubah status ke 'active' tanpa menonaktifkan season lain).
CREATE OR REPLACE FUNCTION public.csc_single_active_season()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF NEW.is_active IS TRUE THEN
    UPDATE public.seasons SET is_active = false WHERE id <> NEW.id AND is_active;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS csc_single_active_season ON public.seasons;
CREATE TRIGGER csc_single_active_season BEFORE INSERT OR UPDATE OF is_active ON public.seasons
  FOR EACH ROW EXECUTE FUNCTION public.csc_single_active_season();

-- -----------------------------------------------------------------------------
-- 5. SEED (hanya jika belum ada) — season, departemen referensi, admin_settings
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.seasons WHERE cabinet_name ILIKE '%dormant%spark%' OR name ILIKE '%dormant%spark%') THEN
    IF EXISTS (SELECT 1 FROM public.seasons WHERE year_start = 2025 AND year_end = 2026) THEN
      RAISE NOTICE 'Seed The Dormant Sparks dilewati: sudah ada season lain untuk 2025/2026.';
    ELSE
      INSERT INTO public.seasons (name, cabinet_name, motto, year_start, year_end, is_active, status, theme_color)
      VALUES ('Periode 2025/2026', 'The Dormant Sparks', 'The Dormants of Impactful Sparks Ecosystem', 2025, 2026,
              NOT EXISTS (SELECT 1 FROM public.seasons WHERE is_active), 'active', '#991b1b');
      RAISE NOTICE 'Seed: season The Dormant Sparks dibuat.';
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.seasons WHERE cabinet_name ILIKE '%renascent%' OR name ILIKE '%renascent%') THEN
    IF EXISTS (SELECT 1 FROM public.seasons WHERE year_start = 2026 AND year_end = 2027) THEN
      RAISE NOTICE 'Seed Renascent dilewati: sudah ada season lain untuk 2026/2027.';
    ELSE
      INSERT INTO public.seasons (name, cabinet_name, year_start, year_end, is_active, status)
      VALUES ('Periode 2026/2027', 'Renascent', 2026, 2027, false, 'planning');
      RAISE NOTICE 'Seed: season Renascent (status planning) dibuat.';
    END IF;
  END IF;
END $$;

INSERT INTO public.departments (name, slug, description) VALUES
  ('Executive', 'executive', 'Board of executives and organizational leadership'),
  ('Marketing', 'marketing', 'Manages content planning, media partners, mail, and invitations'),
  ('Business', 'business', 'Manages business partnerships'),
  ('Operating', 'operating', 'Manages programs, KPIs, evaluations, and SOPs'),
  ('Human Resource', 'hr', 'Manages performance, advocacy, counseling, logbook, and attendance'),
  ('Financial', 'financial', 'Manages reimbursements and financial transactions')
ON CONFLICT DO NOTHING;

INSERT INTO public.admin_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

-- -----------------------------------------------------------------------------
-- 6. BACKFILL NULL season_id -> 'Dormant Sparks' (hanya jika tepat satu kandidat)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_candidates int;
  v_season uuid;
  t text;
  n bigint;
BEGIN
  SELECT count(*), (array_agg(id))[1] INTO v_candidates, v_season
  FROM public.seasons WHERE cabinet_name ILIKE '%dormant%spark%' OR name ILIKE '%dormant%spark%';

  IF v_candidates <> 1 THEN
    RAISE NOTICE 'Backfill season_id DILEWATI: % kandidat season Dormant Sparks (harus tepat 1). Baris NULL dibiarkan.', v_candidates;
    RETURN;
  END IF;

  FOREACH t IN ARRAY ARRAY['performance_rankings', 'advocacy_aspirations', 'counseling_requests', 'logbook_entries', 'events', 'event_attendees', 'programs', 'program_kpis', 'program_evaluations', 'program_partners', 'sop_guides', 'reimbursements', 'reimbursement_attachments', 'financial_transactions', 'member_kas', 'business_partners', 'content_plans', 'media_partners', 'incoming_mails', 'guest_invitations', 'guest_invitation_pics', 'documents', 'admin_reviews', 'admin_revision_logs', 'admin_notifications', 'admin_evaluations', 'timeline_entries', 'content_requests', 'attendance_sessions', 'attendance_session_members', 'external_orders', 'agent_applications', 'partner_offers', 'partner_services', 'broadcast_schedules', 'editorial_plans', 'operating_directory', 'pr_requests', 'pr_jobdesk', 'ai_faqs', 'sop_chatbot_logs'] LOOP
    EXECUTE format('UPDATE public.%I SET season_id = $1 WHERE season_id IS NULL', t) USING v_season;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN RAISE NOTICE 'Backfill %.season_id: % baris -> Dormant Sparks', t, n; END IF;
  END LOOP;

  UPDATE public.members SET current_season_id = v_season WHERE current_season_id IS NULL;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n > 0 THEN RAISE NOTICE 'Backfill members.current_season_id: % baris -> Dormant Sparks', n; END IF;
END $$;

-- members.season_id mengikuti current_season_id (salin nilai yang sudah ada, hanya bila NULL)
UPDATE public.members SET season_id = current_season_id WHERE season_id IS NULL AND current_season_id IS NOT NULL;

-- Setiap anggota dengan current_season_id wajib punya baris season_memberships (tanpa menimpa yang ada)
INSERT INTO public.season_memberships (season_id, member_id, department, role, position, is_active)
SELECT m.current_season_id, m.id, m.department,
       CASE WHEN m.role IN ('BOE', 'C Level', 'Secretary', 'Administration', 'Staff', 'Business Partner', 'Manager')
            THEN m.role ELSE 'Staff' END,
       m.position, coalesce(m.is_active, true)
FROM public.members m
WHERE m.current_season_id IS NOT NULL
ON CONFLICT (season_id, member_id) DO NOTHING;

-- -----------------------------------------------------------------------------
-- 7. QUICK-SETUP KABINET BARU (token sekali pakai, hanya hash yang disimpan)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.season_setup_invites (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_id UUID NOT NULL REFERENCES public.seasons(id) ON DELETE CASCADE,
  token_hash TEXT NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  intended_chair_email TEXT,
  intended_chair_name TEXT,
  intended_role TEXT NOT NULL DEFAULT 'BOE',
  created_by TEXT DEFAULT current_user,
  expires_at TIMESTAMPTZ NOT NULL,
  used_at TIMESTAMPTZ,
  used_by_member_id UUID REFERENCES public.members(id) ON DELETE SET NULL,
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS intended_chair_email TEXT;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS intended_chair_name TEXT;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS intended_role TEXT DEFAULT 'BOE';
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS created_by TEXT DEFAULT current_user;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS used_at TIMESTAMPTZ;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS used_by_member_id UUID REFERENCES public.members(id) ON DELETE SET NULL;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS revoked_at TIMESTAMPTZ;
ALTER TABLE public.season_setup_invites ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT NOW();
CREATE INDEX IF NOT EXISTS idx_season_setup_invites_season_id ON public.season_setup_invites (season_id);
ALTER TABLE public.season_setup_invites ENABLE ROW LEVEL SECURITY;  -- tanpa policy: tertutup untuk anon/authenticated
REVOKE ALL ON public.season_setup_invites FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.season_setup_invites TO service_role;
COMMENT ON TABLE public.season_setup_invites IS 'Token setup sekali pakai untuk ketua kabinet baru. Hanya hash SHA-256 (hex) yang disimpan.';

-- Buat undangan. Mengembalikan token plaintext SEKALI. Hanya service_role / owner (SQL Editor).
CREATE OR REPLACE FUNCTION public.create_season_setup_invite(
  p_season_id uuid,
  p_chair_email text DEFAULT NULL,
  p_chair_name text DEFAULT NULL,
  p_valid_for interval DEFAULT interval '7 days'
) RETURNS TABLE (invite_id uuid, setup_token text, token_expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, extensions AS $$
DECLARE
  v_token text;
  v_status text;
BEGIN
  SELECT s.status INTO v_status FROM public.seasons s WHERE s.id = p_season_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Season % tidak ditemukan', p_season_id USING ERRCODE = 'P0002';
  END IF;
  IF v_status = 'archived' THEN
    RAISE EXCEPTION 'Season % sudah diarsipkan', p_season_id USING ERRCODE = '42501';
  END IF;
  IF p_valid_for IS NULL OR p_valid_for < interval '5 minutes' OR p_valid_for > interval '30 days' THEN
    RAISE EXCEPTION 'Masa berlaku token harus antara 5 menit dan 30 hari' USING ERRCODE = '22023';
  END IF;
  v_token := encode(gen_random_bytes(32), 'hex');
  RETURN QUERY
  INSERT INTO public.season_setup_invites AS i (season_id, token_hash, intended_chair_email, intended_chair_name, expires_at)
  VALUES (p_season_id, encode(digest(v_token, 'sha256'), 'hex'),
          nullif(lower(trim(p_chair_email)), ''), nullif(trim(p_chair_name), ''), now() + p_valid_for)
  RETURNING i.id, v_token, i.expires_at;
END $$;

-- Cek token tanpa memakainya.
CREATE OR REPLACE FUNCTION public.validate_season_setup_invite(p_token text)
RETURNS TABLE (is_valid boolean, reason text, invite_season_id uuid, season_name text,
               season_cabinet_name text, chair_name text, token_expires_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, extensions AS $$
DECLARE
  v public.season_setup_invites%ROWTYPE;
  s public.seasons%ROWTYPE;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN
    RETURN QUERY SELECT false, 'invalid'::text, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::timestamptz;
    RETURN;
  END IF;
  SELECT * INTO v FROM public.season_setup_invites WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex');
  IF NOT FOUND THEN
    RETURN QUERY SELECT false, 'invalid'::text, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::timestamptz;
    RETURN;
  END IF;
  SELECT * INTO s FROM public.seasons WHERE id = v.season_id;
  RETURN QUERY SELECT
    (v.used_at IS NULL AND v.revoked_at IS NULL AND v.expires_at > now() AND s.status IS DISTINCT FROM 'archived'),
    CASE WHEN v.used_at IS NOT NULL THEN 'used'
         WHEN v.revoked_at IS NOT NULL THEN 'revoked'
         WHEN v.expires_at <= now() THEN 'expired'
         WHEN s.status = 'archived' THEN 'season_archived'
         ELSE 'ok' END,
    v.season_id, s.name, s.cabinet_name, v.intended_chair_name, v.expires_at;
END $$;

-- Tukarkan token (sekali pakai, atomik): buat/aktifkan akun ketua di season target.
CREATE OR REPLACE FUNCTION public.redeem_season_setup_invite(
  p_token text,
  p_full_name text DEFAULT NULL,
  p_email text DEFAULT NULL,
  p_nim text DEFAULT NULL
) RETURNS TABLE (redeemed_member_id uuid, redeemed_season_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, extensions AS $$
#variable_conflict use_column
DECLARE
  v public.season_setup_invites%ROWTYPE;
  v_status text;
  v_email text;
  v_name text;
  v_member uuid;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Token setup tidak valid' USING ERRCODE = '28000';
  END IF;
  SELECT * INTO v FROM public.season_setup_invites i
   WHERE i.token_hash = encode(digest(p_token, 'sha256'), 'hex')
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Token setup tidak valid' USING ERRCODE = '28000';
  END IF;
  IF v.used_at IS NOT NULL THEN
    RAISE EXCEPTION 'Token setup sudah dipakai' USING ERRCODE = '28000';
  END IF;
  IF v.revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Token setup sudah dicabut' USING ERRCODE = '28000';
  END IF;
  IF v.expires_at <= now() THEN
    RAISE EXCEPTION 'Token setup sudah kedaluwarsa' USING ERRCODE = '28000';
  END IF;
  SELECT s.status INTO v_status FROM public.seasons s WHERE s.id = v.season_id;
  IF v_status = 'archived' THEN
    RAISE EXCEPTION 'Season sudah diarsipkan' USING ERRCODE = '42501';
  END IF;

  v_email := coalesce(v.intended_chair_email, nullif(lower(trim(p_email)), ''));
  IF v.intended_chair_email IS NOT NULL AND p_email IS NOT NULL AND lower(trim(p_email)) <> v.intended_chair_email THEN
    RAISE EXCEPTION 'Email tidak sesuai dengan undangan' USING ERRCODE = '28000';
  END IF;
  v_name := coalesce(nullif(trim(p_full_name), ''), v.intended_chair_name);
  IF v_name IS NULL THEN
    RAISE EXCEPTION 'Nama lengkap ketua wajib diisi' USING ERRCODE = '22023';
  END IF;

  IF v_email IS NOT NULL THEN
    SELECT m.id INTO v_member FROM public.members m
     WHERE m.current_season_id = v.season_id AND lower(m.email) = v_email
     ORDER BY m.created_at LIMIT 1;
  END IF;
  IF v_member IS NULL THEN
    INSERT INTO public.members (full_name, nim, email, department, role, position, is_active,
                                current_season_id, season_id, has_set_password)
    VALUES (v_name, nullif(trim(p_nim), ''), v_email, 'Executive', v.intended_role, 'Ketua', true,
            v.season_id, v.season_id, false)
    RETURNING id INTO v_member;
  ELSE
    UPDATE public.members m SET is_active = true WHERE m.id = v_member AND m.is_active IS DISTINCT FROM true;
  END IF;

  INSERT INTO public.season_memberships AS sm (season_id, member_id, department, role, position, is_active)
  VALUES (v.season_id, v_member, 'Executive', v.intended_role, 'Ketua', true)
  ON CONFLICT (season_id, member_id) DO UPDATE SET role = EXCLUDED.role, is_active = true, updated_at = now();

  UPDATE public.season_setup_invites i SET used_at = now(), used_by_member_id = v_member WHERE i.id = v.id;
  UPDATE public.seasons s SET setup_completed_at = coalesce(s.setup_completed_at, now()) WHERE s.id = v.season_id;

  RETURN QUERY SELECT v_member, v.season_id;
END $$;

REVOKE ALL ON FUNCTION public.create_season_setup_invite(uuid, text, text, interval) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_season_setup_invite(uuid, text, text, interval) TO service_role;
REVOKE ALL ON FUNCTION public.validate_season_setup_invite(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.validate_season_setup_invite(text) TO anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.redeem_season_setup_invite(text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.redeem_season_setup_invite(text, text, text, text) TO anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 8. RLS & GRANT
--    Policy permisif = perilaku aplikasi saat ini (login kustom dengan anon key).
--    LIHAT "BATASAN KEAMANAN" di header. Policy lama (jika ada) tidak dihapus.
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['seasons', 'departments', 'members', 'season_memberships', 'performance_rankings', 'advocacy_aspirations', 'counseling_requests', 'logbook_entries', 'events', 'event_attendees', 'programs', 'program_kpis', 'program_evaluations', 'program_partners', 'sop_guides', 'reimbursements', 'reimbursement_attachments', 'financial_transactions', 'member_kas', 'business_partners', 'content_plans', 'media_partners', 'incoming_mails', 'guest_invitations', 'guest_invitation_pics', 'documents', 'admin_reviews', 'admin_revision_logs', 'admin_notifications', 'admin_evaluations', 'admin_settings', 'document_templates', 'timeline_entries', 'content_requests', 'attendance_sessions', 'attendance_session_members', 'service_categories', 'external_orders', 'agent_applications', 'partner_offers', 'partner_services', 'broadcast_schedules', 'editorial_plans', 'operating_directory', 'pr_requests', 'pr_jobdesk', 'ai_faqs', 'sop_chatbot_logs'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS csc_app_client_access ON public.%I', t);
    EXECUTE format('CREATE POLICY csc_app_client_access ON public.%I FOR ALL TO anon, authenticated USING (true) WITH CHECK (true)', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO anon, authenticated', t);
    EXECUTE format('REVOKE TRUNCATE, REFERENCES, TRIGGER ON public.%I FROM anon, authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
  END LOOP;
END $$;
-- Season tidak boleh dihapus dari klien (kode tidak pernah menghapus season)
REVOKE DELETE ON public.seasons FROM anon, authenticated;

REVOKE ALL ON FUNCTION public.csc_fill_season_id() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.csc_guard_archived_season() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.csc_sync_member_season() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.csc_ensure_season_membership() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.csc_single_active_season() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.csc_active_season_id() TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.csc_is_season_archived(uuid) TO anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 9. STORAGE (bucket 'sops' dipakai app/(dashboard)/operating/sop) — dilewati jika
--    skema storage Supabase tidak ada (mis. Postgres biasa).
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NULL THEN
    RAISE NOTICE 'storage.buckets tidak ada — bagian storage dilewati.';
    RETURN;
  END IF;
  INSERT INTO storage.buckets (id, name, public) VALUES ('sops', 'sops', true) ON CONFLICT (id) DO NOTHING;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'file_size_limit') THEN
    UPDATE storage.buckets SET file_size_limit = 20971520 WHERE id = 'sops' AND file_size_limit IS NULL;  -- 20 MB
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'allowed_mime_types') THEN
    UPDATE storage.buckets SET allowed_mime_types = ARRAY['application/pdf'] WHERE id = 'sops' AND allowed_mime_types IS NULL;
  END IF;

  IF to_regclass('storage.objects') IS NOT NULL THEN
    BEGIN
      DROP POLICY IF EXISTS csc_sops_read ON storage.objects;
      CREATE POLICY csc_sops_read ON storage.objects FOR SELECT TO anon, authenticated USING (bucket_id = 'sops');
      DROP POLICY IF EXISTS csc_sops_upload ON storage.objects;
      CREATE POLICY csc_sops_upload ON storage.objects FOR INSERT TO anon, authenticated WITH CHECK (bucket_id = 'sops');
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE NOTICE 'Tidak punya hak membuat policy di storage.objects — buat manual via Dashboard > Storage > Policies (SELECT & INSERT untuk bucket sops).';
    END;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 10. KOMENTAR & RELOAD SCHEMA CACHE PostgREST
-- -----------------------------------------------------------------------------
COMMENT ON TABLE public.seasons IS 'Periode kepengurusan / kabinet (The Dormant Sparks, Renascent, ...). status: planning|setup|active|dormant|renascent|archived';
COMMENT ON TABLE public.season_memberships IS 'Jabatan anggota per season; login mewajibkan baris aktif di sini';
COMMENT ON COLUMN public.members.current_season_id IS 'Season akun ini (dipakai login). Disinkronkan dengan members.season_id';
COMMENT ON COLUMN public.members.season_id IS 'Alias season_id untuk halaman Members/Finance; disinkronkan dengan current_season_id';

NOTIFY pgrst, 'reload schema';

COMMIT;
