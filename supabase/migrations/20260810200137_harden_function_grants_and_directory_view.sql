-- ============================================================================
-- Migration : durcissement des privilèges EXECUTE et de la vue annuaire
-- Date      : 2026-08-10
-- Contexte  : audit sécurité §31.2 du 10 août 2026 (advisors Supabase :
--             1 ERROR security_definer_view, ~84 WARN
--             anon/authenticated_security_definer_function_executable).
--
-- PRINCIPES
--   * Migration additive de privilèges uniquement : AUCUNE modification de
--     corps de fonction, AUCUNE modification RLS, AUCUNE modification de
--     données, AUCUNE modification frontend.
--   * Idempotente et rejouable : boucles DO $$ sur pg_proc (les fonctions
--     absentes sont ignorées), REVOKE/GRANT rejouables sans erreur.
--   * Le trigger handle_new_user n'est PAS touché (règle projet : aucune
--     modification sans instruction explicite). Son EXECUTE client reste
--     en l'état ; le déclenchement d'un trigger ne dépend de toute façon
--     pas des privilèges EXECUTE de l'appelant.
--   * Les RPC réellement appelées par des visiteurs anonymes conservent
--     leur EXECUTE anon (vérifié dans le code frontend) :
--       create_transaction, verify_transaction_by_reference,
--       record_analytics_event, record_presence, submit_financing_request,
--       get_active_tontine_members_count, get_analytics_public_whatsapp_clicks.
--
-- POURQUOI REVOKE ... FROM PUBLIC en plus de anon :
--   PostgreSQL accorde par défaut EXECUTE à PUBLIC sur toute fonction ;
--   anon et authenticated en héritent. Révoquer anon seul serait sans effet
--   tant que PUBLIC garde le privilège.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Fonctions réservées aux utilisateurs authentifiés
--    (gardes internes déjà présentes : auth.uid(), is_admin_or_super_admin()…
--     ceci est de la défense en profondeur : un appel anonyme via
--     /rest/v1/rpc/... sera désormais refusé au niveau des privilèges,
--     avant même d'exécuter la fonction).
--    REVOKE PUBLIC + anon, puis GRANT explicite authenticated + service_role.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  fn record;
  fn_names text[] := ARRAY[
    -- RPC admin (garde is_admin_or_super_admin / is_super_admin interne)
    'admin_assign_user_role',
    'admin_delete_member_profile',
    'admin_update_member_profile',
    'admin_list_members_enriched',
    'admin_start_conversation',
    'admin_validate_tontine_payment',
    'admin_set_member_status',
    -- Génération / clôture tontine (admin)
    'generate_daily_tontine_contributions',
    'generate_weekly_tontine_contributions',
    'close_daily_tontine_contributions',
    -- RPC membre (garde auth.uid() interne)
    'member_declare_tontine_payment',
    'member_select_tontine_category',
    'member_unselect_tontine_category',
    'member_reply_to_admin',
    'mark_conversation_messages_read',
    'current_member_status',
    -- Helpers de rôle / messagerie (résultat sans objet pour un anonyme)
    'has_role',
    'is_admin_or_super_admin',
    'is_super_admin',
    'current_user_is_admin_or_super_admin',
    'current_user_is_super_admin',
    'is_admin_conversation',
    'is_current_user_conversation_participant',
    -- Lectures analytics du dashboard admin (garde admin interne)
    'get_analytics_overview',
    'get_analytics_top_pages',
    'get_analytics_top_sources',
    'get_analytics_whatsapp_clicks',
    'get_analytics_daily',
    'get_bourse_conversion_stats',
    'get_presence_counts'
  ];
BEGIN
  FOR fn IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY (fn_names)
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC', fn.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM anon', fn.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
    RAISE NOTICE 'Durci (authenticated seulement) : %', fn.sig;
  END LOOP;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Fonctions trigger : jamais appelées par un client.
--    Le déclenchement des triggers n'exige pas l'EXECUTE de l'appelant
--    (le privilège est évalué pour le propriétaire de la table), donc
--    révoquer tous les rôles clients est sans impact fonctionnel.
--    handle_new_user est volontairement EXCLU (règle projet).
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  fn record;
  fn_names text[] := ARRAY[
    'handle_new_user_profile',
    'sync_user_role',
    'tg_bourse_waitlist_rate_limit',
    'update_conversation_last_message',
    'touch_bourse_rentree_waitlist_updated_at'
  ];
BEGIN
  FOR fn IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY (fn_names)
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC', fn.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM anon', fn.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM authenticated', fn.sig);
    RAISE NOTICE 'Durci (trigger uniquement) : %', fn.sig;
  END LOOP;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Suppression du code mort hérité de Lovable.
--    public.add_demo_contributions() insérait de fausses cotisations dans
--    l'ANCIENNE table contributions pour chaque nouvel utilisateur.
--    Vérifié en Production le 10 août 2026 : AUCUN trigger ne référence
--    cette fonction (pg_trigger). Suppression sans impact.
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.add_demo_contributions();

-- ----------------------------------------------------------------------------
-- 4. Vue annuaire public.member_directory_public.
--    État constaté : anon et authenticated disposaient de TOUS les privilèges
--    (SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER) — hérités
--    d'un GRANT ALL par défaut. Seul le SELECT par authenticated est utilisé
--    (/members, protégé par RoleGuard admin/super_admin côté frontend).
--
--    La vue RESTE volontairement SECURITY DEFINER : c'est ce qui permet
--    d'exposer un sous-ensemble curé de profiles (prénom, nom, avatar,
--    ville, profession, hors super_admin) sans ouvrir la table profiles.
--    Passer en security_invoker la briserait pour des membres non admin si
--    l'annuaire leur était réouvert (RLS profiles = soi-même ou admin).
--    L'ERROR advisor "security_definer_view" est donc un choix assumé et
--    documenté ici ; la surface est réduite aux colonnes listées et aux
--    utilisateurs authentifiés.
-- ----------------------------------------------------------------------------
REVOKE ALL ON TABLE public.member_directory_public FROM PUBLIC;
REVOKE ALL ON TABLE public.member_directory_public FROM anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.member_directory_public FROM authenticated;
GRANT SELECT ON TABLE public.member_directory_public TO authenticated;
GRANT SELECT ON TABLE public.member_directory_public TO service_role;

COMMIT;

-- ============================================================================
-- VÉRIFICATIONS POST-APPLICATION (lecture seule, à exécuter après coup) :
--
--   -- a) anon ne doit plus pouvoir exécuter les fonctions durcies :
--   select p.proname, has_function_privilege('anon', p.oid, 'EXECUTE') as anon_exec
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and p.proname like 'admin_%';
--
--   -- b) la vue ne doit garder que SELECT pour authenticated :
--   select grantee, privilege_type from information_schema.role_table_grants
--   where table_name = 'member_directory_public';
--
--   -- c) add_demo_contributions ne doit plus exister :
--   select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and p.proname = 'add_demo_contributions';
--
-- TESTS FONCTIONNELS À REFAIRE (non destructifs) :
--   * visiteur anonyme : landing, /bourse-rentree (formulaire), /verify-receipt,
--     simulation PaymentModal — doivent fonctionner (RPC anon conservées) ;
--   * membre connecté : sélection catégorie, déclaration paiement ;
--   * admin : /members, validation paiement, onglet Statistiques.
-- ============================================================================
