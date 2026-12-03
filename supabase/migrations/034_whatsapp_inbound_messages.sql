begin;

-- ============================================================
-- DIJO TECHNOLOGIES
-- MIGRATION 034: WHATSAPP INBOUND MESSAGE INFRASTRUCTURE
-- ============================================================
-- Purpose:
--   Secure inbound message storage
--   Idempotent message ingestion
--   Concurrent worker processing
--   Worker lease protection
--   Retry and failure management
--   Backend-only access
-- ============================================================


-- ============================================================
-- 1. MESSAGE PROCESSING STATUS
-- ============================================================

create type public.whatsapp_inbound_message_status as enum (
    'pending',
    'processing',
    'processed',
    'failed'
);


-- ============================================================
-- 2. WHATSAPP INBOUND MESSAGE INBOX
-- ============================================================

create table public.whatsapp_inbound_messages (

    id uuid primary key
        default pg_catalog.gen_random_uuid(),

    phone_number_id text not null,

    provider_message_id text not null,

    sender_whatsapp_number text not null,

    message_type text not null,

    payload jsonb not null,

    provider_timestamp timestamptz not null,

    status public.whatsapp_inbound_message_status
        not null default 'pending',

    attempt_count integer not null default 0,

    max_attempts integer not null default 5,

    available_at timestamptz not null default now(),

    locked_at timestamptz,

    locked_by text,

    lease_token uuid,

    lease_expires_at timestamptz,

    last_attempt_at timestamptz,

    processed_at timestamptz,

    failed_at timestamptz,

    last_error_code text,

    received_at timestamptz not null default now(),

    updated_at timestamptz not null default now(),


    -- Prevent duplicate provider messages.

    constraint whatsapp_inbound_provider_message_unique
        unique (
            phone_number_id,
            provider_message_id
        ),


    -- Validate Meta phone number ID.

    constraint whatsapp_inbound_phone_id_valid
        check (
            phone_number_id ~ '^[0-9]{1,32}$'
        ),


    -- Validate provider message identifier.

    constraint whatsapp_inbound_message_id_valid
        check (
            char_length(provider_message_id)
                between 1 and 512
            and provider_message_id !~ '[[:space:]]'
        ),


    -- Store sender numbers in international E.164 format.

    constraint whatsapp_inbound_sender_valid
        check (
            sender_whatsapp_number
                ~ '^\+[1-9][0-9]{1,14}$'
        ),


    -- Support current and future WhatsApp message types.

    constraint whatsapp_inbound_message_type_valid
        check (
            message_type ~ '^[a-z][a-z0-9_]{0,39}$'
        ),


    -- Only accept JSON objects.

    constraint whatsapp_inbound_payload_object
        check (
            jsonb_typeof(payload) = 'object'
        ),


    -- Limit stored message payload to 64 KiB.

    constraint whatsapp_inbound_payload_size
        check (
            octet_length(payload::text) <= 65536
        ),


    constraint whatsapp_inbound_timestamp_valid
        check (
            isfinite(provider_timestamp)
        ),


    -- Protect retry counters.

    constraint whatsapp_inbound_attempts_valid
        check (
            max_attempts between 1 and 10
            and attempt_count >= 0
            and attempt_count <= max_attempts
        ),


    -- Worker identifier validation.

    constraint whatsapp_inbound_worker_valid
        check (
            locked_by is null
            or (
                char_length(locked_by) between 1 and 128
                and locked_by = btrim(locked_by)
            )
        ),


    -- Processing messages must have a complete lease.
    -- Non-processing messages must have no lease.

    constraint whatsapp_inbound_lease_integrity
        check (
            (
                status = 'processing'
                and locked_at is not null
                and locked_by is not null
                and lease_token is not null
                and lease_expires_at is not null
                and lease_expires_at > locked_at
                and attempt_count > 0
            )
            or
            (
                status <> 'processing'
                and locked_at is null
                and locked_by is null
                and lease_token is null
                and lease_expires_at is null
            )
        ),


    -- Protect terminal state timestamps.

    constraint whatsapp_inbound_terminal_integrity
        check (
            (
                status = 'processed'
                and processed_at is not null
                and failed_at is null
            )
            or
            (
                status = 'failed'
                and failed_at is not null
                and processed_at is null
            )
            or
            (
                status in ('pending', 'processing')
                and processed_at is null
                and failed_at is null
            )
        ),


    -- Store sanitized error codes instead of raw errors
    -- that may contain personal or sensitive information.

    constraint whatsapp_inbound_error_code_valid
        check (
            last_error_code is null
            or last_error_code
                ~ '^[A-Za-z0-9_.:-]{1,100}$'
        )

);


-- ============================================================
-- 3. DATABASE INDEXES
-- ============================================================

create index whatsapp_inbound_pending_idx
on public.whatsapp_inbound_messages (
    available_at,
    received_at,
    id
)
where status = 'pending';


create index whatsapp_inbound_processing_idx
on public.whatsapp_inbound_messages (
    lease_expires_at,
    id
)
where status = 'processing';


create index whatsapp_inbound_sender_idx
on public.whatsapp_inbound_messages (
    phone_number_id,
    sender_whatsapp_number,
    provider_timestamp desc
);


create index whatsapp_inbound_status_idx
on public.whatsapp_inbound_messages (
    status,
    received_at
);


-- ============================================================
-- 4. ROW LEVEL SECURITY
-- ============================================================

alter table public.whatsapp_inbound_messages
enable row level security;


-- No direct table access for application clients or workers.
-- Trusted backend workers must use the controlled RPCs.

revoke all privileges
on table public.whatsapp_inbound_messages
from public, anon, authenticated, service_role;


-- ============================================================
-- 5. SECURE MESSAGE INGESTION
-- ============================================================

create function public.ingest_whatsapp_inbound_message(

    p_phone_number_id text,

    p_provider_message_id text,

    p_sender_whatsapp_number text,

    p_message_type text,

    p_payload jsonb,

    p_provider_timestamp timestamptz

)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$

declare

    v_message_id uuid;

    v_existing_sender text;

    v_existing_type text;

begin

    insert into public.whatsapp_inbound_messages (

        phone_number_id,

        provider_message_id,

        sender_whatsapp_number,

        message_type,

        payload,

        provider_timestamp

    )
    values (

        p_phone_number_id,

        p_provider_message_id,

        p_sender_whatsapp_number,

        p_message_type,

        p_payload,

        p_provider_timestamp

    )

    on conflict (
        phone_number_id,
        provider_message_id
    )
    do nothing

    returning id
    into v_message_id;


    -- Return the newly created message ID.

    if v_message_id is not null then

        return v_message_id;

    end if;


    -- Duplicate webhook deliveries return the original ID.
    -- Existing payload and processing state are not overwritten.

    select

        m.id,

        m.sender_whatsapp_number,

        m.message_type

    into

        v_message_id,

        v_existing_sender,

        v_existing_type

    from public.whatsapp_inbound_messages m

    where m.phone_number_id = p_phone_number_id

      and m.provider_message_id = p_provider_message_id;


    if not found then

        raise exception using

            errcode = '40001',

            message = 'Inbound message ingestion must be retried';

    end if;


    -- Detect inconsistent duplicate message identities.

    if v_existing_sender
            is distinct from p_sender_whatsapp_number

       or v_existing_type
            is distinct from p_message_type

    then

        raise exception using

            errcode = '22023',

            message = 'Conflicting inbound message identity';

    end if;


    return v_message_id;

end;

$function$;


-- ============================================================
-- 6. SECURE WORKER CLAIM FUNCTION
-- ============================================================

create function public.claim_whatsapp_inbound_messages(

    p_worker_id text,

    p_limit integer default 20,

    p_lease_seconds integer default 120

)
returns table (

    message_id uuid,

    phone_number_id text,

    provider_message_id text,

    sender_whatsapp_number text,

    message_type text,

    payload jsonb,

    provider_timestamp timestamptz,

    attempt_count integer,

    max_attempts integer,

    lease_token uuid,

    lease_expires_at timestamptz

)
language plpgsql
security definer
set search_path = ''
as $function$

declare

    v_now timestamptz;

begin

    -- Validate worker parameters.

    if p_worker_id is null

       or char_length(p_worker_id)
            not between 1 and 128

       or p_worker_id <> btrim(p_worker_id)

    then

        raise exception 'Invalid worker identifier';

    end if;


    if p_limit is null

       or p_limit not between 1 and 100

    then

        raise exception 'Claim limit must be between 1 and 100';

    end if;


    if p_lease_seconds is null

       or p_lease_seconds not between 30 and 900

    then

        raise exception 'Lease must be between 30 and 900 seconds';

    end if;


    v_now := clock_timestamp();


    -- Fail abandoned jobs that have exhausted their attempts.
    -- SKIP LOCKED avoids interfering with another worker.

    with exhausted as (

        select m.id

        from public.whatsapp_inbound_messages m

        where (

            (
                m.status = 'processing'
                and m.lease_expires_at <= v_now
            )

            or m.status = 'pending'

        )

        and m.attempt_count >= m.max_attempts

        order by m.received_at, m.id

        limit p_limit

        for update of m skip locked

    )

    update public.whatsapp_inbound_messages m

    set

        status = 'failed',

        failed_at = v_now,

        last_error_code = 'ATTEMPTS_EXHAUSTED',

        locked_at = null,

        locked_by = null,

        lease_token = null,

        lease_expires_at = null,

        updated_at = v_now

    from exhausted e

    where m.id = e.id;


    -- Claim pending messages or recover expired leases.
    -- Each claim receives a new unique lease token.

    return query

    with candidates as (

        select m.id

        from public.whatsapp_inbound_messages m

        where m.attempt_count < m.max_attempts

        and (

            (
                m.status = 'pending'
                and m.available_at <= v_now
            )

            or

            (
                m.status = 'processing'
                and m.lease_expires_at <= v_now
            )

        )

        order by

            case

                when m.status = 'processing'
                    then m.lease_expires_at

                else m.available_at

            end,

            m.received_at,

            m.id

        limit p_limit

        for update of m skip locked

    )

    update public.whatsapp_inbound_messages m

    set

        status = 'processing',

        attempt_count = m.attempt_count + 1,

        locked_at = v_now,

        locked_by = p_worker_id,

        lease_token = pg_catalog.gen_random_uuid(),

        lease_expires_at =

            v_now + make_interval(
                secs => p_lease_seconds
            ),

        last_attempt_at = v_now,

        last_error_code = case

            when m.status = 'processing'
                then 'LEASE_EXPIRED'

            else m.last_error_code

        end,

        updated_at = v_now

    from candidates c

    where m.id = c.id

    returning

        m.id,

        m.phone_number_id,

        m.provider_message_id,

        m.sender_whatsapp_number,

        m.message_type,

        m.payload,

        m.provider_timestamp,

        m.attempt_count,

        m.max_attempts,

        m.lease_token,

        m.lease_expires_at;

end;

$function$;


-- ============================================================
-- 7. COMPLETE, RETRY OR FAIL MESSAGE PROCESSING
-- ============================================================

create function public.finish_whatsapp_inbound_message(

    p_message_id uuid,

    p_worker_id text,

    p_lease_token uuid,

    p_outcome text,

    p_error_code text default null,

    p_retry_after_seconds integer default null

)
returns public.whatsapp_inbound_message_status
language plpgsql
security definer
set search_path = ''
as $function$

declare

    v_message public.whatsapp_inbound_messages%rowtype;

    v_now timestamptz;

    v_delay integer;

    v_status public.whatsapp_inbound_message_status;

begin

    -- Validate required identifiers.

    if p_message_id is null

       or p_worker_id is null

       or p_lease_token is null

    then

        raise exception 'Message, worker and lease identifiers required';

    end if;


    -- Validate the requested outcome.

    if p_outcome is null

       or p_outcome not in (
            'processed',
            'retry',
            'failed'
       )

    then

        raise exception 'Invalid message processing outcome';

    end if;


    -- Validate sanitized error codes.

    if p_outcome in ('retry', 'failed') then

        if p_error_code is null

           or p_error_code
                !~ '^[A-Za-z0-9_.:-]{1,100}$'

        then

            raise exception 'A valid sanitized error code is required';

        end if;

    elsif p_error_code is not null then

        raise exception 'Successful processing cannot include an error code';

    end if;


    -- Validate optional retry delay.

    if p_retry_after_seconds is not null then

        if p_outcome <> 'retry'

           or p_retry_after_seconds
                not between 1 and 3600

        then

            raise exception 'Invalid retry delay';

        end if;

    end if;


    -- Lock the message before checking worker ownership.

    select m.*

    into v_message

    from public.whatsapp_inbound_messages m

    where m.id = p_message_id

    for update;


    if not found then

        raise exception 'Inbound message not found';

    end if;


    v_now := clock_timestamp();


    -- Reject unauthorized or expired worker claims.

    if v_message.status <> 'processing'

       or v_message.locked_by
            is distinct from p_worker_id

       or v_message.lease_token
            is distinct from p_lease_token

       or v_message.lease_expires_at <= v_now

    then

        raise exception using

            errcode = '55000',

            message = 'Invalid or expired message processing lease';

    end if;


    -- Determine the next processing state.

    if p_outcome = 'processed' then

        v_status := 'processed';


    elsif p_outcome = 'failed'

       or v_message.attempt_count >= v_message.max_attempts

    then

        v_status := 'failed';


    else

        v_status := 'pending';


        -- Exponential retry backoff.
        -- Default: 30, 60, 120, 240 seconds.
        -- Maximum delay: 3600 seconds.

        v_delay := coalesce(

            p_retry_after_seconds,

            least(

                3600,

                (
                    30 * power(
                        2::numeric,
                        (v_message.attempt_count - 1)::numeric
                    )
                )::integer

            )

        );

    end if;


    -- Persist the outcome and release the worker lease.

    update public.whatsapp_inbound_messages m

    set

        status = v_status,

        available_at = case

            when v_status = 'pending'

                then v_now + make_interval(
                    secs => v_delay
                )

            else m.available_at

        end,

        processed_at = case

            when v_status = 'processed'

                then v_now

            else null

        end,

        failed_at = case

            when v_status = 'failed'

                then v_now

            else null

        end,

        last_error_code = case

            when v_status = 'processed'

                then null

            else p_error_code

        end,

        locked_at = null,

        locked_by = null,

        lease_token = null,

        lease_expires_at = null,

        updated_at = v_now

    where m.id = p_message_id;


    return v_status;

end;

$function$;


-- ============================================================
-- 8. FUNCTION OWNERSHIP
-- ============================================================

alter function public.ingest_whatsapp_inbound_message(
    text,
    text,
    text,
    text,
    jsonb,
    timestamptz
)
owner to postgres;


alter function public.claim_whatsapp_inbound_messages(
    text,
    integer,
    integer
)
owner to postgres;


alter function public.finish_whatsapp_inbound_message(
    uuid,
    text,
    uuid,
    text,
    text,
    integer
)
owner to postgres;


-- ============================================================
-- 9. REVOKE DEFAULT FUNCTION ACCESS
-- ============================================================

revoke all
on function public.ingest_whatsapp_inbound_message(
    text,
    text,
    text,
    text,
    jsonb,
    timestamptz
)
from public, anon, authenticated, service_role;


revoke all
on function public.claim_whatsapp_inbound_messages(
    text,
    integer,
    integer
)
from public, anon, authenticated, service_role;


revoke all
on function public.finish_whatsapp_inbound_message(
    uuid,
    text,
    uuid,
    text,
    text,
    integer
)
from public, anon, authenticated, service_role;


-- ============================================================
-- 10. GRANT TRUSTED BACKEND ACCESS
-- ============================================================

grant execute
on function public.ingest_whatsapp_inbound_message(
    text,
    text,
    text,
    text,
    jsonb,
    timestamptz
)
to service_role;


grant execute
on function public.claim_whatsapp_inbound_messages(
    text,
    integer,
    integer
)
to service_role;


grant execute
on function public.finish_whatsapp_inbound_message(
    uuid,
    text,
    uuid,
    text,
    text,
    integer
)
to service_role;


-- ============================================================
-- 11. DATABASE DOCUMENTATION
-- ============================================================

comment on table public.whatsapp_inbound_messages is

'DIJO durable WhatsApp inbound message inbox.
Backend-only access through controlled RPCs.
Supports idempotent ingestion, worker leases,
retry management and terminal processing states.';


comment on function public.ingest_whatsapp_inbound_message(
    text,
    text,
    text,
    text,
    jsonb,
    timestamptz
) is

'Ingests a validated WhatsApp message idempotently.
The trusted webhook must verify the provider signature
and authorized phone number ID before calling this RPC.';


comment on function public.claim_whatsapp_inbound_messages(
    text,
    integer,
    integer
) is

'Claims available inbound messages using row-level
locking and unique worker lease tokens.
Recovers abandoned processing jobs.';


comment on function public.finish_whatsapp_inbound_message(
    uuid,
    text,
    uuid,
    text,
    text,
    integer
) is

'Completes, retries or fails an inbound message.
Requires the current worker identifier and an
unexpired matching lease token.';


commit;

-- ============================================================
-- END OF MIGRATION 034
-- DIJO TECHNOLOGIES
-- EVERYTHING LOCAL. ONE CHAT.
-- LET'S DIG IN.
-- ============================================================
