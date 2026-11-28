import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

export function runCatalogInvariants({ root, sql, check }) {
  const config = fs.readFileSync(path.join(root, "supabase/config.toml"), "utf8");
  const api = config.match(/^\[api\][^\S\r\n]*\r?\n([\s\S]*?)(?=^\[|(?![\s\S]))/m)?.[1];
  const exposed = JSON.parse(api?.match(/^schemas\s*=\s*(\[[^\]]*\])/m)?.[1] ?? "null");
  assert.ok(Array.isArray(exposed), "Read [api].schemas from supabase/config.toml");

  const tables = `pg_class c join pg_namespace n on n.oid=c.relnamespace`;
  const functions = `pg_proc p join pg_namespace n on n.oid=p.pronamespace`;
  const roles = `cross join (values ('anon'),('authenticated'),('service_role')) as roles(role_name)`;
  const privileges = `cross join (values ('SELECT'),('INSERT'),('UPDATE'),('DELETE'),
    ('TRUNCATE'),('REFERENCES'),('TRIGGER')) as privileges(privilege)`;
  const signature = `n.nspname || '.' || p.proname || '(' || oidvectortypes(p.proargtypes) || ')'`;
  const facts = {
    privateGrants: sql(`select c.relname || ':' || role_name || ':' || privilege from ${tables}
      ${roles} ${privileges} where n.nspname='private' and c.relkind in ('r','p','f')
      and has_table_privilege(role_name,c.oid,privilege) order by 1`),
    privateWithoutRls: sql(`select c.relname from ${tables}
      where n.nspname='private' and c.relkind in ('r','p','f') and not c.relrowsecurity order by 1`),
    unfixed: sql(`select ${signature} from ${functions}
      where n.nspname in ('public','private') and p.prosecdef
      and not exists (select from unnest(p.proconfig) s
        where starts_with(s, 'search_path=') and btrim(split_part(s, '=', 2)) <> ''
        and strpos(s, '$user') = 0) order by 1`),
    anonDefiners: sql(`select ${signature} from ${functions}
      where n.nspname='public' and p.prosecdef and has_function_privilege('anon',p.oid,'EXECUTE') order by 1`),
    publicWithoutRls: sql(`select distinct c.relname from ${tables} ${roles} ${privileges}
      where n.nspname='public' and c.relkind in ('r','p','f') and not c.relrowsecurity
      and role_name in ('anon','authenticated') and has_table_privilege(role_name,c.oid,privilege) order by 1`),
  };
  console.log("Catalog evidence", JSON.stringify(facts));
  assert.equal(facts.privateGrants, "", "Private table grants to API roles");
  check("Catalog private table privileges", "select true");
  check(`Catalog private schema is unexposed (note: private tables without RLS: ${facts.privateWithoutRls.replaceAll("\n", ", ") || "none"})`,
    `select ${!exposed.includes("private")}`);
  assert.equal(facts.unfixed, "", "SECURITY DEFINER functions without a fixed search_path");
  check("Catalog SECURITY DEFINER search paths", "select true");
  const allowed = [
    "public.beta_signup_mode()", // Pre-auth signup mode.
    "public.consume_password_reset_rate_limit(text)", // Pre-auth password reset throttle.
    "public.consume_resend_confirmation_rate_limit(text)", // Pre-auth confirmation resend throttle.
    "public.read_billing_plan_allowances()", // Public pricing allowances.
    "public.read_billing_plan_contract(text)", // Public plan lookup.
  ];
  assert.deepEqual(facts.anonDefiners.split("\n").filter(Boolean), allowed, "Anon SECURITY DEFINER grants");
  check("Catalog anon SECURITY DEFINER allow-list", "select true");
  assert.equal(facts.publicWithoutRls, "", "Public tables with client grants and no RLS");
  check("Catalog client-accessible public tables use RLS", "select true");
}
