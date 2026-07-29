-- ============================================================================
-- Sebpay - infrastructure de paiement Mobile Money
--
-- Migration preparatoire uniquement :
-- * aucune cle API ;
-- * aucun appel reseau ;
-- * aucune modification des paiements existants ;
-- * le parcours manuel actuel reste fonctionnel grace au defaut "manual" ;
-- * les donnees techniques Sebpay sont isolees dans des tables sans acces client.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Metadonnees non sensibles exposees avec les paiements de cotisation
-- ----------------------------------------------------------------------------
ALTER TABLE public.contribution_payments
  ADD COLUMN IF NOT EXISTS payment_gateway text NOT NULL DEFAULT 'manual',
  ADD COLUMN IF NOT EXISTS currency text NOT NULL DEFAULT 'XAF',
  ADD COLUMN IF NOT EXISTS gateway_status text,
  ADD COLUMN IF NOT EXISTS mobile_money_operator text,
  ADD COLUMN IF NOT EXISTS initiated_at timestamptz,
  ADD COLUMN IF NOT EXISTS confirmed_at timestamptz,
  ADD COLUMN IF NOT EXISTS failed_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_status_checked_at timestamptz;

-- ADD CONSTRAINT n'accepte pas IF NOT EXISTS : garde explicite pour rester
-- rejouable, comme les ADD COLUMN IF NOT EXISTS ci-dessus.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.contribution_payments'::regclass
      AND conname = 'contribution_payments_gateway_check'
  ) THEN
    ALTER TABLE public.contribution_payments
      ADD CONSTRAINT contribution_payments_gateway_check
        CHECK (payment_gateway IN ('manual', 'sebpay'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.contribution_payments'::regclass
      AND conname = 'contribution_payments_currency_check'
  ) THEN
    ALTER TABLE public.contribution_payments
      ADD CONSTRAINT contribution_payments_currency_check
        CHECK (currency = 'XAF');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.contribution_payments'::regclass
      AND conname = 'contribution_payments_mobile_money_operator_check'
  ) THEN
    ALTER TABLE public.contribution_payments
      ADD CONSTRAINT contribution_payments_mobile_money_operator_check
        CHECK (
          mobile_money_operator IS NULL
          OR mobile_money_operator IN ('mtn_momo', 'orange_money')
        );
  END IF;
END;
$$;

COMMENT ON COLUMN public.contribution_payments.payment_gateway IS
  'Passerelle ayant traite le paiement : manual pour le parcours historique, sebpay pour l API Sebpay.';
COMMENT ON COLUMN public.contribution_payments.currency IS
  'Devise ISO 4217. Le Cercle des Titans utilise XAF.';
COMMENT ON COLUMN public.contribution_payments.gateway_status IS
  'Statut technique Sebpay normalise pour affichage et suivi, distinct du statut metier.';
COMMENT ON COLUMN public.contribution_payments.mobile_money_operator IS
  'Operateur interne normalise : mtn_momo ou orange_money.';

CREATE INDEX IF NOT EXISTS idx_contribution_payments_gateway_status_created
  ON public.contribution_payments (payment_gateway, gateway_status, created_at DESC);

-- ----------------------------------------------------------------------------
-- 2. Metadonnees sensibles Sebpay
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.sebpay_payment_metadata (
  contribution_payment_id uuid PRIMARY KEY
    REFERENCES public.contribution_payments(id)
    ON DELETE CASCADE,
  gateway_transaction_id text UNIQUE,
  idempotency_key text NOT NULL UNIQUE
    CHECK (char_length(idempotency_key) BETWEEN 16 AND 128),
  payer_phone text NOT NULL
    CHECK (payer_phone ~ '^\+[1-9][0-9]{7,14}$'),
  gateway_response jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.sebpay_payment_metadata IS
  'Metadonnees sensibles Sebpay. Aucun acces direct anon ou authenticated.';
COMMENT ON COLUMN public.sebpay_payment_metadata.gateway_transaction_id IS
  'Identifiant de transaction retourne par Sebpay.';
COMMENT ON COLUMN public.sebpay_payment_metadata.idempotency_key IS
  'Cle serveur empechant la creation repetee du meme paiement Sebpay.';
COMMENT ON COLUMN public.sebpay_payment_metadata.payer_phone IS
  'Numero du payeur normalise au format E.164.';
COMMENT ON COLUMN public.sebpay_payment_metadata.gateway_response IS
  'Derniere reponse Sebpay utile au diagnostic, sans secret ni cle API.';

-- Maintien automatique de updated_at, via la fonction de convention du projet.
DROP TRIGGER IF EXISTS update_sebpay_payment_metadata_updated_at
  ON public.sebpay_payment_metadata;
CREATE TRIGGER update_sebpay_payment_metadata_updated_at
  BEFORE UPDATE ON public.sebpay_payment_metadata
  FOR EACH ROW
  EXECUTE FUNCTION public.update_updated_at_column();

ALTER TABLE public.sebpay_payment_metadata ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.sebpay_payment_metadata FROM PUBLIC;
REVOKE ALL ON public.sebpay_payment_metadata FROM anon;
REVOKE ALL ON public.sebpay_payment_metadata FROM authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE
  ON public.sebpay_payment_metadata
  TO service_role;

-- ----------------------------------------------------------------------------
-- 3. Journal idempotent des webhooks Sebpay
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.sebpay_webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_key text NOT NULL UNIQUE
    CHECK (char_length(event_key) BETWEEN 16 AND 128),
  event_type text,
  gateway_transaction_id text,
  contribution_payment_id uuid
    REFERENCES public.contribution_payments(id)
    ON DELETE SET NULL,
  signature_hash text,
  payload jsonb NOT NULL,
  processing_status text NOT NULL DEFAULT 'received'
    CHECK (processing_status IN ('received', 'processed', 'ignored', 'failed')),
  processing_error text,
  received_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz
);

COMMENT ON TABLE public.sebpay_webhook_events IS
  'Journal technique idempotent des webhooks Sebpay. Aucun acces direct anon ou authenticated.';
COMMENT ON COLUMN public.sebpay_webhook_events.event_key IS
  'Identifiant Sebpay ou empreinte SHA-256 stable calculee cote Edge Function.';
COMMENT ON COLUMN public.sebpay_webhook_events.signature_hash IS
  'Empreinte de la signature recue ; la signature brute et les secrets ne sont jamais stockes.';
COMMENT ON COLUMN public.sebpay_webhook_events.payload IS
  'Payload webhook brut necessaire a l audit technique.';

CREATE INDEX IF NOT EXISTS idx_sebpay_webhook_events_gateway_transaction
  ON public.sebpay_webhook_events (gateway_transaction_id)
  WHERE gateway_transaction_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_sebpay_webhook_events_status_received
  ON public.sebpay_webhook_events (processing_status, received_at DESC);

CREATE INDEX IF NOT EXISTS idx_sebpay_webhook_events_payment
  ON public.sebpay_webhook_events (contribution_payment_id)
  WHERE contribution_payment_id IS NOT NULL;

ALTER TABLE public.sebpay_webhook_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.sebpay_webhook_events FROM PUBLIC;
REVOKE ALL ON public.sebpay_webhook_events FROM anon;
REVOKE ALL ON public.sebpay_webhook_events FROM authenticated;

GRANT SELECT, INSERT, UPDATE
  ON public.sebpay_webhook_events
  TO service_role;

-- Privileges explicites pour les futures Edge Functions Sebpay.
GRANT SELECT, INSERT, UPDATE
  ON public.contribution_payments
  TO service_role;

COMMIT;
