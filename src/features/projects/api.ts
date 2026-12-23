/**
 * Reading projects from the database.
 *
 * Every project comes with its text in all available languages; `pickText`
 * chooses the visitor's language, falling back to the language the founder
 * wrote it in.
 */
import { supabase } from '@/lib/supabase';
import { publicFileUrl } from '@/lib/supabase';
import type { Database } from '@/lib/database.types';
import type { Language } from '@/i18n';
import { DONATION_ONLY } from '@/lib/focus';

type Tables = Database['public']['Tables'];
type Enums = Database['public']['Enums'];
export type FundingModel = Enums['funding_model'];
export type ProjectStatus = Enums['project_status'];
type Translation = Pick<Tables['project_translations']['Row'], 'language' | 'title' | 'tagline'> &
  Partial<Pick<Tables['project_translations']['Row'], 'summary' | 'story' | 'risks'>>;

function client() {
  if (!supabase) throw new Error('not_configured');
  return supabase;
}

/** The translation in `lang`, else the original language, else any. */
/**
 * The project text in the visitor's language. Translations are optional and may be partial
 * (say, only a title and summary): any field left empty falls back to the original language.
 */
export function pickText<T extends { language: Language }>(rows: T[], lang: string, original: Language) {
  const own = rows.find(r => r.language === lang);
  const base = rows.find(r => r.language === original) ?? rows[0];
  if (!own) return { text: base, isFallback: !!base && base.language !== lang };
  if (!base || base === own) return { text: own, isFallback: false };
  const merged: T = { ...base };
  for (const [key, value] of Object.entries(own)) {
    if (typeof value !== 'string' || value.trim()) (merged as Record<string, unknown>)[key] = value;
  }
  return { text: merged, isFallback: false };
}

export function daysLeft(endsAt: string | null): number {
  if (!endsAt) return 0;
  return Math.max(0, Math.ceil((new Date(endsAt).getTime() - Date.now()) / 86_400_000));
}

// ---------------------------------------------------------------------------
// Project cards (lists)
// ---------------------------------------------------------------------------
const CARD_COLUMNS = `
  id, slug, model, category_id, region_id, location, cover_image_path, original_language,
  target_amount, raised_amount, backer_count, funded_percent, status, is_featured, is_demo, ends_at, created_at,
  fund_verified_at, fund_registration_number,
  project_translations ( language, title, tagline ),
  evaluations ( overall_score, is_published ),
  owner:profiles!projects_owner_id_fkey ( full_name, founder_profiles!founder_profiles_user_id_fkey ( display_name, is_verified ) )
`;

type CardRow = {
  id: string;
  slug: string;
  model: FundingModel;
  category_id: string;
  region_id: string | null;
  location: string | null;
  cover_image_path: string | null;
  original_language: Language;
  target_amount: number;
  raised_amount: number;
  backer_count: number;
  funded_percent: number | null;
  status: ProjectStatus;
  is_featured: boolean;
  is_demo: boolean;
  ends_at: string | null;
  created_at: string;
  fund_verified_at: string | null;
  fund_registration_number: string | null;
  project_translations: Translation[];
  evaluations: { overall_score: number | null; is_published: boolean } | null;
  owner: { full_name: string; founder_profiles: { display_name: string; is_verified: boolean } | null } | null;
};

export type ProjectCardData = {
  id: string;
  slug: string;
  model: FundingModel;
  categoryId: string;
  regionId: string | null;
  location: string | null;
  coverUrl: string | null;
  targetAmount: number;
  raisedAmount: number;
  backerCount: number;
  fundedPercent: number;
  status: ProjectStatus;
  /** A made-up sample for the demo, not a real project. */
  isDemo: boolean;
  /** The fund's registration number when Fundy has verified the fund, otherwise null. */
  verifiedFund: string | null;
  endsAt: string | null;
  translations: Translation[];
  originalLanguage: Language;
  founderName: string;
  founderVerified: boolean;
  score: number | null;
};

function toCard(row: CardRow): ProjectCardData {
  return {
    id: row.id,
    slug: row.slug,
    model: row.model,
    categoryId: row.category_id,
    regionId: row.region_id,
    location: row.location,
    coverUrl: publicFileUrl('project-images', row.cover_image_path),
    targetAmount: row.target_amount,
    raisedAmount: row.raised_amount,
    backerCount: row.backer_count,
    fundedPercent: Math.round(row.funded_percent ?? 0),
    status: row.status,
    isDemo: row.is_demo,
    verifiedFund: row.fund_verified_at ? (row.fund_registration_number ?? '') : null,
    endsAt: row.ends_at,
    translations: row.project_translations,
    originalLanguage: row.original_language,
    founderName: row.owner?.founder_profiles?.display_name ?? row.owner?.full_name ?? '',
    founderVerified: row.owner?.founder_profiles?.is_verified ?? false,
    score: row.evaluations?.is_published ? (row.evaluations.overall_score ?? null) : null,
  };
}

export type ProjectSort = 'most_funded' | 'newest' | 'ending_soon' | 'most_backers' | 'target_low';
export type ProjectFilters = {
  search?: string;
  model?: FundingModel | null;
  category?: string | null;
  region?: string | null;
  status?: 'live' | 'funded' | 'all';
  sort?: ProjectSort;
  featured?: boolean;
  excludeId?: string;
  /** Only these projects (e.g. the user's saved ones). */
  ids?: string[];
  page?: number; // 1-based
  pageSize?: number;
};

export async function listProjects(filters: ProjectFilters): Promise<{ items: ProjectCardData[]; total: number }> {
  const db = client();
  const pageSize = filters.pageSize ?? 12;
  const page = Math.max(1, filters.page ?? 1);

  let ids: string[] | null = null;
  if (filters.search && filters.search.trim().length >= 2) {
    const { data, error } = await db.rpc('search_project_ids', { p_query: filters.search });
    if (error) throw error;
    ids = data ?? [];
    if (ids.length === 0) return { items: [], total: 0 };
  }

  let query = db.from('projects').select(CARD_COLUMNS, { count: 'exact' });
  // Only approved projects are listed (owners also see their drafts through RLS — exclude them here).
  if (filters.status === 'live') query = query.eq('status', 'active');
  else if (filters.status === 'funded') query = query.in('status', ['funded', 'completed']);
  else query = query.in('status', ['active', 'funded', 'completed', 'unsuccessful']);
  if (ids) query = query.in('id', ids);
  if (filters.ids) query = query.in('id', filters.ids);
  if (filters.model) query = query.eq('model', filters.model);
  if (filters.category) query = query.eq('category_id', filters.category);
  if (filters.region) query = query.eq('region_id', filters.region);
  if (filters.featured) query = query.eq('is_featured', true);
  // Donation-only: real equity/reward projects already live run to their end; samples of them are hidden.
  if (DONATION_ONLY) query = query.or('model.eq.donation,is_demo.eq.false');
  if (filters.excludeId) query = query.neq('id', filters.excludeId);

  switch (filters.sort ?? 'most_funded') {
    case 'newest':
      query = query.order('starts_at', { ascending: false, nullsFirst: false });
      break;
    case 'ending_soon':
      query = query.order('status', { ascending: true }).order('ends_at', { ascending: true });
      break;
    case 'most_backers':
      query = query.order('backer_count', { ascending: false });
      break;
    case 'target_low':
      query = query.order('target_amount', { ascending: true });
      break;
    default:
      // Real projects before the hackathon samples, which are far better funded and would
      // otherwise fill the home page. Makes no difference once the samples are removed.
      query = query.order('is_demo', { ascending: true }).order('funded_percent', { ascending: false });
  }
  query = query.order('id').range((page - 1) * pageSize, page * pageSize - 1);

  const { data, error, count } = await query.returns<CardRow[]>();
  if (error) throw error;
  return { items: (data ?? []).map(toCard), total: count ?? 0 };
}

// ---------------------------------------------------------------------------
// One project (detail page)
// ---------------------------------------------------------------------------
const DETAIL_COLUMNS = `
  ${CARD_COLUMNS.replace(
    'project_translations ( language, title, tagline )',
    'project_translations ( language, title, tagline, summary, story, risks )',
  )
    .replace('evaluations ( overall_score, is_published )', 'evaluations ( * )')
    .replace(
      'owner:profiles!projects_owner_id_fkey ( full_name, founder_profiles!founder_profiles_user_id_fkey ( display_name, is_verified ) )',
      'owner:profiles!projects_owner_id_fkey ( id, full_name, avatar_path, founder_profiles!founder_profiles_user_id_fkey ( * ) )',
    )},
  owner_id, min_contribution, allow_addons_only, starts_at,
  pay_after_registration, registration_due_at, registration_confirmed_at, pledge_payment_due_at, charge_at,
  registration_number_confirmed,
  budget_items ( id, position, category, description, amount ),
  milestones ( id, position, title, description, target_label, release_percent, status, evidence, spent_amount, receipt_paths, approved_at ),
  reward_tiers ( id, position, title, description, amount, items, estimated_delivery, quantity_limit, claimed_count,
    kind, compare_at_amount, image_paths, long_description, is_featured, is_digital, is_hidden, per_backer_limit,
    available_from, available_until, reward_components ( id, position, name, quantity ) ),
  equity_terms ( * ),
  project_updates ( id, title, body, likes_count, created_at, author:profiles!project_updates_author_id_fkey ( full_name ) ),
  comments ( id, body, created_at, parent_id, is_backer, author:profiles!comments_author_id_fkey ( id, full_name, city, avatar_path ) )
`;

type DetailRow = Omit<CardRow, 'evaluations' | 'owner'> & {
  owner_id: string;
  min_contribution: number;
  allow_addons_only: boolean;
  starts_at: string | null;
  registration_number_confirmed: string | null;
  evaluations: Tables['evaluations']['Row'] | null;
} & PledgeDates & {
    owner: {
      id: string;
      full_name: string;
      avatar_path: string | null;
      founder_profiles: Tables['founder_profiles']['Row'] | null;
    } | null;
    budget_items: Pick<Tables['budget_items']['Row'], 'id' | 'position' | 'category' | 'description' | 'amount'>[];
    milestones: Pick<
      Tables['milestones']['Row'],
      | 'id'
      | 'position'
      | 'title'
      | 'description'
      | 'target_label'
      | 'release_percent'
      | 'status'
      | 'evidence'
      | 'spent_amount'
      | 'receipt_paths'
      | 'approved_at'
    >[];
    reward_tiers: (Omit<Tables['reward_tiers']['Row'], 'project_id'> & {
      reward_components: Pick<Tables['reward_components']['Row'], 'id' | 'position' | 'name' | 'quantity'>[];
    })[];
    equity_terms: Tables['equity_terms']['Row'] | null;
    project_updates: {
      id: string;
      title: string;
      body: string;
      likes_count: number;
      created_at: string;
      author: { full_name: string } | null;
    }[];
    comments: {
      id: string;
      body: string;
      created_at: string;
      parent_id: string | null;
      is_backer: boolean;
      author: { id: string; full_name: string; city: string | null; avatar_path: string | null } | null;
    }[];
  };

export type ProjectComment = DetailRow['comments'][number] & { replies: DetailRow['comments'] };

/** Musharakah without a company yet: investors pledge, then pay once an MChJ is registered. */
type PledgeDates = Pick<
  Tables['projects']['Row'],
  'pay_after_registration' | 'registration_due_at' | 'registration_confirmed_at' | 'pledge_payment_due_at' | 'charge_at'
>;
export type PayLater = {
  payAfterRegistration: boolean;
  registrationDueAt: string | null;
  registrationConfirmedAt: string | null;
  pledgePaymentDueAt: string | null;
  /** The day pledged cards are charged: the registration deadline + 1 day. */
  chargeAt: string | null;
};
const toPayLater = (r: PledgeDates): PayLater => ({
  payAfterRegistration: r.pay_after_registration,
  registrationDueAt: r.registration_due_at,
  registrationConfirmedAt: r.registration_confirmed_at,
  pledgePaymentDueAt: r.pledge_payment_due_at,
  chargeAt: r.charge_at,
});

export type ProjectDetail = ProjectCardData &
  PayLater & {
    ownerId: string;
    minContribution: number;
    allowAddonsOnly: boolean;
    /** The company number an admin checked (pay-after-registration raises). */
    registrationNumberConfirmed: string | null;
    startsAt: string | null;
    evaluation: Tables['evaluations']['Row'] | null;
    founder: Tables['founder_profiles']['Row'] | null;
    founderAvatarUrl: string | null;
    budget: DetailRow['budget_items'];
    milestones: DetailRow['milestones'];
    rewards: DetailRow['reward_tiers'];
    equity: Tables['equity_terms']['Row'] | null;
    updates: DetailRow['project_updates'];
    comments: ProjectComment[];
  };

const byPosition = (a: { position: number }, b: { position: number }) => a.position - b.position;
const newestFirst = (a: { created_at: string }, b: { created_at: string }) => b.created_at.localeCompare(a.created_at);

/** A project by its URL slug, or null if it doesn't exist / isn't visible. */
export async function getProject(slug: string): Promise<ProjectDetail | null> {
  const { data, error } = await client()
    .from('projects')
    .select(DETAIL_COLUMNS)
    .eq('slug', slug)
    .returns<DetailRow[]>()
    .maybeSingle();
  if (error) throw error;
  if (!data) return null;

  const card = toCard({
    ...data,
    evaluations: data.evaluations,
    owner: data.owner
      ? {
          full_name: data.owner.full_name,
          founder_profiles: data.owner.founder_profiles,
        }
      : null,
  });
  const topLevel = data.comments.filter(c => !c.parent_id).sort(newestFirst);
  const replies = data.comments.filter(c => c.parent_id).sort((a, b) => a.created_at.localeCompare(b.created_at));

  return {
    ...card,
    ownerId: data.owner_id,
    minContribution: data.min_contribution,
    allowAddonsOnly: data.allow_addons_only,
    registrationNumberConfirmed: data.registration_number_confirmed,
    startsAt: data.starts_at,
    ...toPayLater(data),
    evaluation: data.evaluations?.is_published ? data.evaluations : null,
    founder: data.owner?.founder_profiles ?? null,
    founderAvatarUrl: publicFileUrl('avatars', data.owner?.avatar_path),
    budget: [...data.budget_items].sort(byPosition),
    milestones: [...data.milestones].sort(byPosition),
    rewards: [...data.reward_tiers]
      .sort(byPosition)
      .map(r => ({ ...r, reward_components: [...r.reward_components].sort(byPosition) })),
    equity: data.equity_terms,
    updates: [...data.project_updates].sort(newestFirst),
    comments: topLevel.map(c => ({ ...c, replies: replies.filter(r => r.parent_id === c.id) })),
  };
}

// ---------------------------------------------------------------------------
// Home page numbers
// ---------------------------------------------------------------------------
export type PlatformStats = {
  raised: number;
  backers: number;
  live_projects: number;
  public_projects: number;
  equity_projects: number;
  regions: number;
};

export async function getPlatformStats(): Promise<PlatformStats> {
  const { data, error } = await client().rpc('platform_stats');
  if (error) throw error;
  return data as PlatformStats;
}

// ---------------------------------------------------------------------------
// Signed-in actions
// ---------------------------------------------------------------------------
export async function getSavedProjectIds(userId: string): Promise<string[]> {
  const { data, error } = await client().from('follows').select('project_id').eq('user_id', userId);
  if (error) throw error;
  return data.map(r => r.project_id);
}

export async function setSaved(userId: string, projectId: string, saved: boolean) {
  const db = client();
  const { error } = saved
    ? await db.from('follows').insert({ user_id: userId, project_id: projectId })
    : await db.from('follows').delete().eq('user_id', userId).eq('project_id', projectId);
  if (error && error.code !== '23505') throw error; // 23505 = already saved
}

export async function postComment(projectId: string, authorId: string, body: string, parentId?: string) {
  const { error } = await client()
    .from('comments')
    .insert({ project_id: projectId, author_id: authorId, body: body.trim(), parent_id: parentId ?? null });
  if (error) throw error;
}

export async function contribute(args: {
  projectId: string;
  amount: number;
  paymentMethod: Enums['payment_method'];
  rewardTierId?: string | null;
  anonymous?: boolean;
  /** Optional tip for Fundy on a donation; not part of the project's total. */
  tipAmount?: number;
}): Promise<string> {
  const { data, error } = await client().rpc('contribute', {
    p_project_id: args.projectId,
    p_amount: args.amount,
    p_payment_method: args.paymentMethod,
    p_reward_tier_id: args.rewardTierId ?? undefined,
    p_is_anonymous: args.anonymous ?? false,
    p_tip_amount: args.tipAmount ?? 0,
  });
  if (error) throw error;
  return data;
}

/** Pay a Musharakah pledge once the founder's company is registered (simulated payment). */
export async function payPledge(contributionId: string, paymentMethod: Enums['payment_method']) {
  const { error } = await client().rpc('pay_pledge', {
    p_contribution_id: contributionId,
    p_payment_method: paymentMethod,
  });
  if (error) throw error;
}

/** One payment for several rewards and add-ons (+ extra support). Prices are taken by the database. */
export async function contributeCart(args: {
  projectId: string;
  items: { rewardId: string; quantity: number }[];
  extra: number;
  paymentMethod: Enums['payment_method'];
  anonymous?: boolean;
}): Promise<string> {
  const { data, error } = await client().rpc('contribute_cart', {
    p_project_id: args.projectId,
    p_items: args.items.map(i => ({ reward_id: i.rewardId, quantity: i.quantity })),
    p_extra_amount: args.extra,
    p_payment_method: args.paymentMethod,
    p_is_anonymous: args.anonymous ?? false,
  });
  if (error) throw error;
  return data;
}

// ---------------------------------------------------------------------------
// Dashboards
// ---------------------------------------------------------------------------
export type MyContribution = {
  id: string;
  amount: number;
  payment_method: Enums['payment_method'];
  equity_share_pct: number | null;
  status: Enums['contribution_status'];
  is_anonymous: boolean;
  created_at: string;
  reward: { title: string } | null;
  extra_amount: number;
  tip_amount: number;
  contribution_items: { quantity: number; unit_amount: number; reward: { title: string } | null }[];
  project:
    | ({
        slug: string;
        model: FundingModel;
        status: ProjectStatus;
        original_language: Language;
        project_translations: Translation[];
        ends_at: string | null;
        milestones: { release_percent: number; status: Enums['milestone_status'] }[];
        equity_terms: { distribution_schedule: Enums['distribution_schedule'] } | null;
      } & PledgeDates)
    | null;
};

export type Receipt = {
  id: string;
  amount: number;
  tip_amount: number;
  payment_method: Enums['payment_method'];
  status: Enums['contribution_status'];
  created_at: string;
  backer: { full_name: string } | null;
  project: {
    slug: string;
    original_language: Language;
    fund_verified_at: string | null;
    fund_registration_number: string | null;
    project_translations: Translation[];
    owner: {
      full_name: string;
      founder_profiles: { display_name: string; organization: string | null } | null;
    } | null;
  } | null;
};

/** One contribution as a receipt. Only the backer can read it (row level security). */
export async function getReceipt(id: string): Promise<Receipt | null> {
  const { data, error } = await client()
    .from('contributions')
    .select(
      `id, amount, tip_amount, payment_method, status, created_at,
       backer:profiles!contributions_backer_id_fkey ( full_name ),
       project:projects ( slug, original_language, fund_verified_at, fund_registration_number,
         project_translations ( language, title, tagline ),
         owner:profiles!projects_owner_id_fkey ( full_name,
           founder_profiles!founder_profiles_user_id_fkey ( display_name, organization ) ) )`,
    )
    .eq('id', id)
    .returns<Receipt[]>()
    .maybeSingle();
  if (error) throw error;
  return data;
}

/** The signed-in user's contributions, newest first. */
export async function getMyContributions(userId: string): Promise<MyContribution[]> {
  const { data, error } = await client()
    .from('contributions')
    .select(
      `id, amount, payment_method, equity_share_pct, status, is_anonymous, created_at, extra_amount, tip_amount,
       contribution_items ( quantity, unit_amount, reward:reward_tiers ( title ) ),
       reward:reward_tiers ( title ),
       project:projects ( slug, model, status, ends_at, original_language,
         pay_after_registration, registration_due_at, registration_confirmed_at, pledge_payment_due_at, charge_at, project_translations ( language, title, tagline ),
         milestones ( release_percent, status ), equity_terms ( distribution_schedule ) )`,
    )
    .eq('backer_id', userId)
    .order('created_at', { ascending: false })
    .returns<MyContribution[]>();
  if (error) throw error;
  return data ?? [];
}

/** Projects the user owns, in every status (drafts included), newest first. */
export type MyProject = ProjectCardData &
  PayLater & {
    reviewNote: string | null;
    organizerType: Database['public']['Enums']['organizer_type'] | null;
  };

export async function getMyProjects(userId: string): Promise<MyProject[]> {
  const { data, error } = await client()
    .from('projects')
    .select(
      `${CARD_COLUMNS}, review_note, organizer_type,
       pay_after_registration, registration_due_at, registration_confirmed_at, pledge_payment_due_at, charge_at`,
    )
    .eq('owner_id', userId)
    .order('created_at', { ascending: false })
    .returns<(CardRow & PledgeDates & { review_note: string | null; organizer_type: MyProject['organizerType'] })[]>();
  if (error) throw error;
  return (data ?? []).map(row => ({
    ...toCard(row),
    ...toPayLater(row),
    reviewNote: row.review_note,
    organizerType: row.organizer_type,
  }));
}
