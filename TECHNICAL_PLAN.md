# AI Client Opportunity Engine — Technical Plan (Phase 0)

This is the deliverable your brief asks for before any implementation starts: complete technical plan, file structure, database schema, component architecture, and roadmap. The full runnable schema is in the companion file `schema.sql` (already validated against Postgres's actual grammar — 94 statements, no syntax errors).

Once you confirm or correct the assumptions in Section 1, I'll start Phase 1 following your explain → implement → self-review → test cadence.

---

## 1. Assumptions & the few places I deviated (read this first)

Your brief was silent or open-ended on a handful of things. Here's what I defaulted to — flag anything you want changed:

1. **Hosting:** Vercel (app) + Supabase Cloud (Postgres/Auth/Storage). Both have free tiers that comfortably cover one agency's usage.
2. **AI provider:** Claude, called server-side only, behind a swappable `AIProvider` interface (Section 6). Default model is Claude Sonnet 5, with Haiku 4.5 as a cheaper option for lightweight tasks like reply classification.
3. **Discovery MVP:** manual entry + CSV import + "research this URL" (no search needed) + Google Places API (New) as the first real search integration. I'm **not** building a Google Maps or LinkedIn scraper — that breaks those platforms' terms and your own "no unauthorized scraping" rule. Since you already work with UK-based clients, I've also modeled an optional Companies House adapter (free, official UK company registry) — say the word if you want it in the actual MVP cut or left for later. Note its limits: it gives you company name, SIC industry code, and incorporation date (a genuine timing signal), but not phone/website — the research step still needs to find those.
4. **Roles:** Owner + Member are active now; Admin/Viewer already exist in the `workspace_role` enum, so turning them on later is a UI change, not a migration.
5. **Dashboard (Phase 4):** ships wired to real queries immediately but will mostly show empty states until Phases 5–10 add campaigns/leads/scores/outreach. That's expected, not a bug — matches your own MVP priority list, which doesn't require the dashboard to be "full" early.
6. **Design continuity:** you've already got a dark-UI agency site and a SaaS landing page. Want Phase 13's marketing site to share that visual language, or should this product's design system start fresh?
7. **Environment note:** I can keep building this phase-by-phase right here and hand you real code files each time, but this chat environment can't provision a live Supabase project or run a persistent dev server — you'll pull the code into your own repo and connect real Supabase/Vercel/Anthropic keys. If you'd rather do the whole build as one continuous session with a live terminal, Claude Code is built for exactly that; otherwise I'm glad to keep going here, phase by phase.

---

## 2. Technology stack

| Layer | Choice | Why |
|---|---|---|
| Framework | Next.js 16, App Router, TypeScript | Current stable (Turbopack default, Node 20+). File-based routing maps directly onto your route list. Next.js 15 (maintenance LTS until Oct 2026) is the fallback if any dependency lags behind 16. |
| Styling / UI | Tailwind CSS + shadcn/ui (Radix primitives) | Fastest path to a premium, non-templated dark UI with full control over design tokens — no fighting a component library's opinions later. |
| Charts | Recharts | Clean, composable, good dark-theme support for dashboard/analytics. |
| Drag-and-drop | dnd-kit | Powers the CRM Kanban (Section 16 of your brief). |
| Database + Auth | Supabase (Postgres + Auth + RLS + Storage) | RLS enforces workspace isolation at the database layer, not just in app code — the strongest form of "a user must never access another workspace's data." |
| Supabase/Next.js glue | `@supabase/ssr` | The current officially-recommended package; the older `@supabase/auth-helpers-nextjs` is in maintenance mode and Supabase directs new projects to `ssr`. Pattern: a browser client for Client Components, a server client for Server Components/Actions/Route Handlers, and middleware that refreshes the session cookie. Server-side auth checks use `supabase.auth.getUser()`, which re-verifies against the auth server, rather than trusting a decoded session. |
| Backend logic | Next.js Server Actions + Route Handlers | Keeps secrets server-side by construction. |
| AI layer | Anthropic Claude via server-side Messages API calls, behind an `AIProvider` interface | Swappable provider/model via env config; never called from the browser. |
| Validation | Zod | Shared schemas between client forms and server handlers. |
| Deployment | Vercel + Supabase Cloud | Matches your "GitHub-compatible, deployment-ready" requirement. |

No deviation from your preferred stack — Next.js + Supabase is what's used throughout.

---

## 3. Multi-tenant architecture & security model

```
auth.users (Supabase)
   └─ profiles
   └─ workspace_members ── workspaces
                              └─ campaigns
                                   └─ leads
                                        ├─ lead_research
                                        ├─ lead_scores
                                        ├─ outreach_messages
                                        └─ activities / tasks
```

Core rules, enforced in `schema.sql`:

- **Every workspace-owned table carries `workspace_id`** (denormalized onto `lead_research`, `lead_scores`, `outreach_messages`, `activities`, and `tasks` even though some of those only strictly need `lead_id` — this keeps every RLS policy a single indexed lookup instead of a join, and it's auto-filled by a trigger, never client-supplied).
- **RLS is the source of truth for isolation**, not app-layer checks. The recurring policy shape is: a row is visible/writable only if its `workspace_id` is one the caller belongs to (`workspace_members`), with deletes on the more consequential tables restricted to `owner`/`admin`.
- **The server never trusts a client-supplied `workspace_id`** for writes — even with RLS as a backstop, API routes re-derive the workspace from the authenticated user's own memberships before inserting anything.
- **`activities` is append-only** (no update/delete policy — default-deny), so the audit trail your brief asks for ("every important action should be recorded") can't be quietly edited later.
- **The service-role key is isolated** to a small number of server-only modules (guarded with the `server-only` package so any accidental client import fails at build time), used only for privileged jobs like webhooks — never for normal request handling.
- **Workspace bootstrap** uses a `security definer` Postgres function (`create_workspace`) to solve the chicken-and-egg problem of inserting the first membership row for a workspace that has no members yet.

---

## 4. Database schema

Full DDL is in `schema.sql`: 12 tables, 7 enums, indexes (including a trigram index on `leads.business_name` for the debounced search your brief asks for), a unique constraint preventing duplicate leads per workspace by website, `updated_at` triggers, the `create_workspace` bootstrap function, and complete RLS policies for every table.

Table summary (fields match your brief's field lists):

- `profiles`, `workspaces`, `workspace_members` — identity and tenancy
- `campaigns` — a lead-gen goal (industry/location/services/ideal-client free text, so nothing is hardcoded to graphic design)
- `leads` — the core record, deduped per workspace by `lower(website_url)`
- `lead_research` — AI findings, evidence array, confidence level, `insufficient_evidence` as a first-class status (not just a string to remember to write)
- `lead_scores` — the five weighted sub-scores + `overall_score` + human-readable `score_reasoning[]` + the exact `weights_used` snapshot (so old scores stay explainable even if you retune weights later)
- `outreach_messages` — drafts, with `reviewed_by_user` as a real gate before `sent_at` can be set
- `activities` — append-only audit trail
- `tasks`, `subscriptions`, `usage_records` — follow-ups and future billing scaffolding, no Stripe wiring yet

---

## 5. Folder & file structure

```
├─ app/
│  ├─ (marketing)/
│  │  ├─ page.tsx                 → /
│  │  ├─ features/page.tsx        → /features
│  │  ├─ how-it-works/page.tsx    → /how-it-works
│  │  ├─ pricing/page.tsx         → /pricing
│  │  ├─ faq/page.tsx             → /faq
│  │  ├─ login/page.tsx           → /login
│  │  ├─ signup/page.tsx          → /signup
│  │  └─ layout.tsx
│  ├─ app/                        → the authenticated product
│  │  │   (note: this literally means a folder named "app" inside the
│  │  │    App Router's root "app" directory, since your spec wants a
│  │  │    literal "/app" URL prefix — a little unusual to look at, but
│  │  │    completely valid Next.js)
│  │  ├─ layout.tsx                (auth guard + workspace shell + nav)
│  │  ├─ dashboard/page.tsx
│  │  ├─ campaigns/page.tsx
│  │  ├─ campaigns/[id]/page.tsx
│  │  ├─ discover/page.tsx
│  │  ├─ leads/page.tsx
│  │  ├─ leads/[id]/page.tsx
│  │  ├─ research/page.tsx
│  │  ├─ outreach/page.tsx
│  │  ├─ pipeline/page.tsx
│  │  ├─ analytics/page.tsx
│  │  ├─ team/page.tsx
│  │  └─ settings/page.tsx
│  └─ api/
│     ├─ discover/route.ts
│     ├─ leads/import/route.ts
│     ├─ leads/[id]/research/route.ts
│     ├─ leads/[id]/score/route.ts
│     ├─ leads/[id]/outreach/route.ts
│     ├─ outreach/[id]/send/route.ts
│     └─ webhooks/.../route.ts
├─ components/
│  ├─ ui/              (shadcn primitives: button, card, dialog, table, badge…)
│  ├─ dashboard/  ├─ campaigns/  ├─ leads/  ├─ pipeline/  ├─ outreach/  ├─ marketing/
├─ lib/
│  ├─ supabase/
│  │  ├─ client.ts      (createBrowserClient — Client Components)
│  │  └─ server.ts      (createServerClient — Server Components/Actions/Routes)
│  ├─ ai/
│  │  ├─ provider.ts    (AIProvider interface)
│  │  ├─ anthropic.ts   (adapter — Section 6)
│  │  └─ prompts/
│  ├─ discovery/
│  │  ├─ provider.ts    (DiscoveryProvider interface)
│  │  ├─ manual.ts  ├─ csv.ts  ├─ google-places.ts  ├─ companies-house.ts
│  ├─ scoring/engine.ts
│  └─ validation/*.ts   (zod schemas, shared client + server)
├─ types/                (generated Supabase types + domain types)
├─ supabase/
│  ├─ migrations/0001_core_schema.sql
│  └─ config.toml
├─ middleware.ts          (session refresh, per @supabase/ssr pattern)
├─ .env.example
└─ package.json
```

---

## 6. Service layer abstractions

**Discovery provider interface** — every source normalizes into the same shape before it ever touches the `leads` table:

```typescript
// lib/discovery/provider.ts
export interface RawBusinessResult {
  businessName: string;
  industry?: string;
  location?: string;
  websiteUrl?: string;
  phone?: string;
  publicContactRoute?: string;
  sourceReference: string; // Google Place ID, Companies House number, CSV row id...
}

export interface DiscoveryProvider {
  id: 'manual' | 'csv' | 'url' | 'google_places' | 'companies_house';
  search(params: { industry?: string; location?: string; keywords?: string[] }):
    Promise<RawBusinessResult[]>;
}
```

**AI provider interface** — matches the five functions in your brief, with "insufficient evidence" as a real enum value rather than a string the model might forget to say:

```typescript
// lib/ai/provider.ts
export interface AIProvider {
  generateBusinessResearch(input: ResearchInput): Promise<ResearchOutput>;
  generateOpportunityScore(input: ScoreInput): Promise<ScoreOutput>;
  generateServiceRecommendation(input: ServiceRecInput): Promise<ServiceRecOutput>;
  generateOutreachDraft(input: OutreachInput): Promise<OutreachOutput>;
  classifyReply(input: ReplyInput): Promise<ReplyClassification>;
}

export interface ResearchOutput {
  businessSummary: string;
  websiteObservations: string;
  brandObservations: string;
  socialPresenceObservations: string;
  identifiedProblems: string[];
  recommendedServices: string[];
  recommendedOutreachAngle: string;
  evidence: string[];                 // must trace back to something actually observed
  confidence: 'low' | 'medium' | 'high';
  status: 'complete' | 'insufficient_evidence';
}
```

The Anthropic adapter uses Claude's structured-output/tool-use pattern to force this exact shape back — the model isn't free-texting JSON that we then hope parses. Every prompt in `lib/ai/prompts/` explicitly instructs the model to only assert what's in the supplied evidence and to return `insufficient_evidence` rather than invent detail, matching Section 12 of your brief.

**Scoring engine** — a pure function, not an AI call, so scores stay deterministic and auditable given the same sub-scores:

```typescript
// lib/scoring/engine.ts
const DEFAULT_WEIGHTS = {
  serviceFit: 0.30, need: 0.25, businessPotential: 0.20,
  timing: 0.15, reachability: 0.10,
};

export function computeOpportunityScore(subscores: SubScores, weights = DEFAULT_WEIGHTS) {
  const overall = Math.round(
    subscores.serviceFit * weights.serviceFit +
    subscores.need * weights.need +
    subscores.businessPotential * weights.businessPotential +
    subscores.timing * weights.timing +
    subscores.reachability * weights.reachability
  );
  return { overall, reasoning: buildReasoning(subscores, weights) };
}
```

Weights are stored per-workspace (`jsonb` column, defaulting to the above) so they're configurable later without a migration, per your brief.

---

## 7. Component architecture (by route)

- **Dashboard** — `StatsGrid`, `OpportunityTrendChart`, `PipelineOverview`, `TopOpportunityLeads`, `RecentActivityFeed`, `FollowUpReminders`, all with real empty states
- **Campaigns** — `CampaignList`, `CampaignForm`, `CampaignDetail`
- **Discover** — `DiscoveryForm` (provider picker + filters), `DiscoveryResultsTable` (review before import — nothing saves silently)
- **Leads** — `LeadsTable` (paginated, filterable, debounced search), `LeadDetailPage` composed of `BusinessOverviewCard`, `ScoreCard` (with breakdown + reasoning), `ResearchPanel`, `ActionBar` (Research Again / Generate Outreach / Add Note / Follow-up / Status / Assign)
- **Outreach** — `OutreachComposer` (AI draft + inline edit + channel tabs), `OutreachHistory`
- **Pipeline** — `KanbanBoard` (dnd-kit, one column per `lead_status`), `LeadCard`
- **Analytics** — `FilterBar` (campaign/period/member/industry), `ConversionFunnelChart`, `MetricCards`, real empty states when data's thin
- **Team** — `MemberList`, `InviteForm`, `PerMemberStats`
- **Settings** — `WorkspaceSettings`, `ScoringWeightsEditor`, `ProviderSettings`, `BillingPlaceholder`

When we get to Phase 1, I'll pull in the frontend-design skill for the actual token/typography choices so the dark UI reads as intentional rather than generic shadcn defaults.

---

## 8. API surface

| Action | Route / mechanism | Notes |
|---|---|---|
| Bootstrap workspace | `create_workspace` RPC | called once at signup |
| Campaign CRUD | Server Actions | zod-validated |
| Run discovery | `POST /api/discover` | picks provider by id → normalize → dedupe → insert |
| Import CSV | `POST /api/leads/import` | streamed parse, dedupes against the unique website index |
| Research a lead | `POST /api/leads/[id]/research` | SSRF-guarded server fetch of the site, then `AIProvider.generateBusinessResearch` |
| Score a lead | `POST /api/leads/[id]/score` | AI sub-scores → `computeOpportunityScore` |
| Generate outreach | `POST /api/leads/[id]/outreach` | draft only — `status` starts at `draft`, never auto-sent |
| Approve & send | `POST /api/outreach/[id]/send` | blocked unless `reviewed_by_user = true` |
| Update pipeline status | Server Action on the Kanban card | always writes an `activities` row |

---

## 9. Security & compliance checklist

- RLS on every table (done in `schema.sql`); server never trusts a client-supplied `workspace_id` for writes.
- Service-role key confined to a few server-only modules, guarded by the `server-only` package.
- Zod validation on every mutation boundary.
- Rate limiting on discovery, research, and outreach-send endpoints specifically — they're the ones that cost money or can be abused.
- **SSRF protection for "research this URL":** the server-side fetch must reject internal/reserved IP ranges (loopback, RFC1918, link-local), enforce a timeout and response-size cap, and re-apply the same checks on every redirect hop rather than trusting the final URL.
- **Outreach compliance:** every draft carries clear sender identification and an easy opt-out line; no bulk/purchased lists — only leads sourced through your own campaigns; keep the per-lead audit trail so a "stop contacting us" request is honorable. I'm not a lawyer, so treat this as general practice rather than legal advice — worth a quick check with someone qualified once you're sending at real volume, since the US (CAN-SPAM) and UK/EU (GDPR/PECR) rules differ.
- **Data minimization:** only store publicly available business contact info; deleting a lead cascades to its research/scores/messages automatically (already modeled via `on delete cascade`).

---

## 10. Environment variables

```bash
# Supabase
NEXT_PUBLIC_SUPABASE_URL=
NEXT_PUBLIC_SUPABASE_ANON_KEY=
SUPABASE_SERVICE_ROLE_KEY=        # server-only, never exposed to the client

# AI provider (swappable via lib/ai/provider.ts)
AI_PROVIDER=anthropic
ANTHROPIC_API_KEY=                # server-only
AI_MODEL=claude-sonnet-5

# Discovery providers — add as you enable them
GOOGLE_PLACES_API_KEY=
COMPANIES_HOUSE_API_KEY=

# App
NEXT_PUBLIC_APP_URL=http://localhost:3000
```

---

## 11. Development roadmap

| Phase | Scope | Notes |
|---|---|---|
| 0 | This plan | ✅ done — `TECHNICAL_PLAN.md` + `schema.sql` |
| 1 | Project setup & design system | Repo init, Tailwind/shadcn tokens (dark charcoal + indigo/violet + emerald/amber/red), base layout primitives, marketing shell |
| 2 | Auth & workspace | `@supabase/ssr` wiring, email/password (+ optional Google OAuth), `create_workspace` hookup, invite flow skeleton |
| 3 | Database & core models | Run `schema.sql`, generate TS types (`supabase gen types typescript`), data-access layer |
| 4 | Dashboard | Real queries, expected-empty states until later phases add data |
| 5 | Campaigns | CRUD form + list + detail |
| 6 | Lead database & import | Manual add, CSV import, "research this URL," Google Places adapter |
| 7 | AI research | `AIProvider` + Anthropic adapter, SSRF-guarded fetch, wired to lead detail |
| 8 | Opportunity scoring | Scoring engine + weight config + score card UI |
| 9 | Outreach drafting | Composer UI, edit/approve flow, per-channel templates |
| 10 | CRM pipeline | Kanban (dnd-kit), status → activities logging |
| 11 | Team features | Invite, assign, per-member stats |
| 12 | Analytics | Funnel + filters, real aggregation queries |
| 13 | Marketing website | Public routes + landing copy (Section 19 of your brief) |
| 14 | Testing & security review | RLS test suite, auth edge cases, rate limits, SSRF checks |
| 15 | Deployment | Vercel + Supabase production project, custom domain |

Phases 2–3, 6–10 are your MVP critical path per Section 26 of your brief; 4, 11–13 can lag slightly since they depend on data the earlier phases produce.

---

## 12. What's next

Reply with any corrections to Section 1, or just say "go" and I'll start Phase 1: repo scaffold + design tokens + base layout, following the explain → implement → self-review → test cadence from your build rules.
