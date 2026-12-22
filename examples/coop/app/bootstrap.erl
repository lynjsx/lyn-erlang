-module(bootstrap).

-export([init/0, init/1, ensure_schema/0, seed_if_empty/0]).

init() ->
    DbPath = resolve_db_path(undefined),
    init_with_path(DbPath).

init(Cfg) ->
    DbPath = resolve_db_path(Cfg),
    init_with_path(DbPath).

resolve_db_path(Cfg) ->
    case os:getenv("COOP_DATA_DIR") of
        Dir when is_list(Dir), Dir =/= "" ->
            Clean = string:trim(Dir, trailing, "/"),
            list_to_binary(filename:join(Clean, "coop.sqlite"));
        _ ->
            case Cfg of
                undefined ->
                    <<"database/app.sqlite">>;
                _ ->
                    lyn_config:resolve_path(Cfg, <<"database/app.sqlite">>)
            end
    end.

init_with_path(DbPath) ->
    {ok, _} = lyn_db:connect(DbPath),
    ensure_schema(),
    seed_if_empty(),
    register_permissions(),
    %% Roles come from the store on every request, so a changed role or a removed member counts at once
    lyn_auth:set_user_loader(fun(SessionUser) ->
        case coop_store:get_member_by_id(maps:get(<<"id">>, SessionUser, 0)) of
            undefined -> undefined;
            Member -> coop_auth:build_auth_user(Member)
        end
    end),
    ok.

register_permissions() ->
    lyn_permissions:define_role(<<"director">>, [<<"*">>]),
    lyn_permissions:define_role(<<"staff">>, [
        <<"coop.member">>,
        <<"coop.staff">>,
        <<"coop.approvals">>,
        <<"coop.petty_cash">>,
        <<"coop.store.manage">>,
        <<"coop.raffles.manage">>,
        <<"coop.loans.config">>
    ]),
    lyn_permissions:define_role(<<"member">>, [<<"coop.member">>]),
    ok.

ensure_schema() ->
    Statements = [
        <<"CREATE TABLE IF NOT EXISTS \"coop_state\" ("
          "\"key\" TEXT UNIQUE, "
          "\"value\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"sessions\" ("
          "\"sid\" TEXT UNIQUE, "
          "\"member_id\" INTEGER, "
          "\"created_at\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"members\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"member_no\" TEXT, "
          "\"full_name\" TEXT, "
          "\"email\" TEXT, "
          "\"status\" TEXT, "
          "\"is_director\" INTEGER DEFAULT 0, "
          "\"board_role\" TEXT, "
          "\"is_employee\" INTEGER DEFAULT 0, "
          "\"staff_role\" TEXT, "
          "\"share_capital\" REAL DEFAULT 0, "
          "\"savings_balance\" REAL DEFAULT 0, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"loan_configs\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"code\" TEXT, "
          "\"name\" TEXT, "
          "\"category\" TEXT, "
          "\"interest_rate\" REAL DEFAULT 0, "
          "\"max_amount\" REAL DEFAULT 0, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"loans\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"loan_no\" TEXT, "
          "\"member_id\" INTEGER, "
          "\"config_id\" INTEGER, "
          "\"principal\" REAL DEFAULT 0, "
          "\"balance\" REAL DEFAULT 0, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"co_maker_requests\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"loan_id\" INTEGER, "
          "\"co_maker_id\" INTEGER, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"store_products\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"sku\" TEXT, "
          "\"name\" TEXT, "
          "\"category\" TEXT, "
          "\"price\" REAL DEFAULT 0, "
          "\"stock\" INTEGER DEFAULT 0, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"store_orders\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"order_no\" TEXT, "
          "\"member_id\" INTEGER, "
          "\"total\" REAL DEFAULT 0, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"petty_cash_vouchers\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"voucher_no\" TEXT, "
          "\"amount\" REAL DEFAULT 0, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"petty_cash_replenishments\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"amount\" REAL DEFAULT 0, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"board_resolutions\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"resolution_no\" TEXT, "
          "\"title\" TEXT, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"raffles\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"title\" TEXT, "
          "\"ticket_price\" REAL DEFAULT 0, "
          "\"status\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"savings_txns\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"member_id\" INTEGER, "
          "\"type\" TEXT, "
          "\"amount\" REAL DEFAULT 0, "
          "\"balance_after\" REAL DEFAULT 0, "
          "\"created_at\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>,

        <<"CREATE TABLE IF NOT EXISTS \"audit_logs\" ("
          "\"id\" INTEGER UNIQUE, "
          "\"actor_id\" INTEGER, "
          "\"action\" TEXT, "
          "\"entity\" TEXT, "
          "\"created_at\" TEXT, "
          "\"payload\" TEXT NOT NULL)">>
    ],
    lists:foreach(fun(Sql) -> ok = lyn_db:exec_raw(Sql) end, Statements),
    ok.

seed_if_empty() ->
    case lyn_db:query_one(<<"SELECT \"key\" FROM \"coop_state\" WHERE \"key\" = ?">>, [<<"nextIds">>]) of
        undefined ->
            seed_data();
        _ ->
            ok
    end.

seed_data() ->
    DemoHash = lyn_auth:hash_password(<<"coop1234">>),
    Members = seed_members(DemoHash),
    LoanConfigs = seed_loan_configs(),
    StoreProducts = seed_store_products(),
    Loans = seed_loans(hd(LoanConfigs)),
    CoMakerRequests = seed_co_maker_requests(),
    StoreOrders = seed_store_orders(),
    PettyCashMeta = #{
        <<"fundLimit">> => 25000,
        <<"balance">> => 18450,
        <<"lowThreshold">> => 5000,
        <<"custodianName">> => <<"Sofia Cruz">>
    },
    PettyCashVouchers = seed_petty_cash_vouchers(),
    PettyCashReplenishments = seed_petty_cash_replenishments(),
    BoardResolutions = seed_board_resolutions(),
    Raffles = seed_raffles(),
    SavingsTxns = seed_savings_txns(),
    AuditLogs = seed_audit_logs(),
    NextIds = #{
        <<"member">> => 8,
        <<"loanConfig">> => 5,
        <<"loan">> => 4,
        <<"coMaker">> => 6,
        <<"product">> => 9,
        <<"order">> => 3,
        <<"voucher">> => 4,
        <<"replenishment">> => 2,
        <<"resolution">> => 4,
        <<"raffle">> => 3,
        <<"ticket">> => 15,
        <<"txn">> => 8,
        <<"audit">> => 4
    },
    Treasury = #{
        <<"cashOnHand">> => 420000,
        <<"interestEarned">> => 18450,
        <<"feesEarned">> => 3250,
        <<"storeRevenue">> => 48920,
        <<"dividendsPaid">> => 12400
    },
    lyn_db:transaction(fun() ->
        %% Re-check inside transaction for idempotency
        case lyn_db:query_one(<<"SELECT \"key\" FROM \"coop_state\" WHERE \"key\" = ?">>, [<<"nextIds">>]) of
            undefined ->
                put_state(<<"nextIds">>, NextIds),
                put_state(<<"treasury">>, Treasury),
                put_state(<<"pettyCash">>, PettyCashMeta),
                lists:foreach(fun insert_member/1, Members),
                lists:foreach(fun insert_loan_config/1, LoanConfigs),
                lists:foreach(fun insert_loan/1, Loans),
                lists:foreach(fun insert_co_maker/1, CoMakerRequests),
                lists:foreach(fun insert_product/1, StoreProducts),
                lists:foreach(fun insert_order/1, StoreOrders),
                lists:foreach(fun insert_voucher/1, PettyCashVouchers),
                lists:foreach(fun insert_replenishment/1, PettyCashReplenishments),
                lists:foreach(fun insert_resolution/1, BoardResolutions),
                lists:foreach(fun insert_raffle/1, Raffles),
                lists:foreach(fun insert_txn/1, SavingsTxns),
                lists:foreach(fun insert_audit/1, AuditLogs),
                ok;
            _ ->
                ok
        end
    end).

put_state(Key, Val) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"coop_state\" (\"key\", \"value\") VALUES (?, ?)">>,
        [Key, lyn_json:encode(Val)]
    ).

insert_member(M) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"members\" "
          "(\"id\", \"member_no\", \"full_name\", \"email\", \"status\", \"is_director\", \"board_role\", "
          "\"is_employee\", \"staff_role\", \"share_capital\", \"savings_balance\", \"payload\") "
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, M),
            maps:get(<<"memberCode">>, M, undefined),
            maps:get(<<"name">>, M, undefined),
            maps:get(<<"email">>, M, undefined),
            maps:get(<<"status">>, M, undefined),
            bool_int(maps:get(<<"isDirector">>, M, false)),
            maps:get(<<"boardRole">>, M, undefined),
            bool_int(maps:get(<<"isEmployee">>, M, false)),
            maps:get(<<"staffRole">>, M, undefined),
            maps:get(<<"shareCapital">>, M, 0),
            maps:get(<<"regularSavings">>, M, 0),
            lyn_json:encode(M)
        ]
    ).

insert_loan_config(C) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"loan_configs\" "
          "(\"id\", \"code\", \"name\", \"category\", \"interest_rate\", \"max_amount\", \"payload\") "
          "VALUES (?, ?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, C),
            maps:get(<<"code">>, C, undefined),
            maps:get(<<"name">>, C, undefined),
            maps:get(<<"interestMethod">>, C, undefined),
            maps:get(<<"interestRateAnnual">>, C, 0),
            maps:get(<<"maxAmount">>, C, 0),
            lyn_json:encode(C)
        ]
    ).

insert_loan(L) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"loans\" "
          "(\"id\", \"loan_no\", \"member_id\", \"config_id\", \"principal\", \"balance\", \"status\", \"payload\") "
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, L),
            maps:get(<<"loanNumber">>, L, undefined),
            maps:get(<<"memberId">>, L, undefined),
            maps:get(<<"configId">>, L, undefined),
            maps:get(<<"principal">>, L, 0),
            maps:get(<<"remainingBalance">>, L, 0),
            maps:get(<<"status">>, L, undefined),
            lyn_json:encode(L)
        ]
    ).

insert_co_maker(R) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"co_maker_requests\" "
          "(\"id\", \"loan_id\", \"co_maker_id\", \"status\", \"payload\") VALUES (?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, R),
            maps:get(<<"loanId">>, R, undefined),
            maps:get(<<"coMakerId">>, R, undefined),
            maps:get(<<"status">>, R, undefined),
            lyn_json:encode(R)
        ]
    ).

insert_product(P) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"store_products\" "
          "(\"id\", \"sku\", \"name\", \"category\", \"price\", \"stock\", \"payload\") VALUES (?, ?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, P),
            maps:get(<<"sku">>, P, undefined),
            maps:get(<<"name">>, P, undefined),
            maps:get(<<"category">>, P, undefined),
            maps:get(<<"memberPrice">>, P, 0),
            maps:get(<<"stock">>, P, 0),
            lyn_json:encode(P)
        ]
    ).

insert_order(O) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"store_orders\" "
          "(\"id\", \"order_no\", \"member_id\", \"total\", \"status\", \"payload\") VALUES (?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, O),
            maps:get(<<"orderNumber">>, O, undefined),
            maps:get(<<"memberId">>, O, undefined),
            maps:get(<<"totalAmount">>, O, 0),
            maps:get(<<"status">>, O, undefined),
            lyn_json:encode(O)
        ]
    ).

insert_voucher(V) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"petty_cash_vouchers\" "
          "(\"id\", \"voucher_no\", \"amount\", \"status\", \"payload\") VALUES (?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, V),
            maps:get(<<"voucherNo">>, V, undefined),
            maps:get(<<"amount">>, V, 0),
            maps:get(<<"status">>, V, undefined),
            lyn_json:encode(V)
        ]
    ).

insert_replenishment(R) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"petty_cash_replenishments\" "
          "(\"id\", \"amount\", \"status\", \"payload\") VALUES (?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, R),
            maps:get(<<"amount">>, R, 0),
            <<"completed">>,
            lyn_json:encode(R)
        ]
    ).

insert_resolution(B) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"board_resolutions\" "
          "(\"id\", \"resolution_no\", \"title\", \"status\", \"payload\") VALUES (?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, B),
            maps:get(<<"code">>, B, undefined),
            maps:get(<<"title">>, B, undefined),
            maps:get(<<"status">>, B, undefined),
            lyn_json:encode(B)
        ]
    ).

insert_raffle(Raf) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"raffles\" "
          "(\"id\", \"title\", \"ticket_price\", \"status\", \"payload\") VALUES (?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, Raf),
            maps:get(<<"title">>, Raf, undefined),
            0,
            maps:get(<<"status">>, Raf, undefined),
            lyn_json:encode(Raf)
        ]
    ).

insert_txn(Tx) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"savings_txns\" "
          "(\"id\", \"member_id\", \"type\", \"amount\", \"balance_after\", \"created_at\", \"payload\") "
          "VALUES (?, ?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, Tx),
            maps:get(<<"memberId">>, Tx, undefined),
            maps:get(<<"txnType">>, Tx, undefined),
            maps:get(<<"amount">>, Tx, 0),
            maps:get(<<"balanceAfter">>, Tx, 0),
            maps:get(<<"createdAt">>, Tx, undefined),
            lyn_json:encode(Tx)
        ]
    ).

insert_audit(A) ->
    lyn_db:execute(
        <<"INSERT OR REPLACE INTO \"audit_logs\" "
          "(\"id\", \"actor_id\", \"action\", \"entity\", \"created_at\", \"payload\") "
          "VALUES (?, ?, ?, ?, ?, ?)">>,
        [
            maps:get(<<"id">>, A),
            undefined,
            maps:get(<<"action">>, A, undefined),
            maps:get(<<"target">>, A, undefined),
            maps:get(<<"createdAt">>, A, undefined),
            lyn_json:encode(A)
        ]
    ).

bool_int(true) -> 1;
bool_int(_) -> 0.

seed_members(DemoHash) ->
    [
        #{
            <<"id">> => 1,
            <<"memberCode">> => <<"COOP-2026-001">>,
            <<"name">> => <<"Elena Santos">>,
            <<"email">> => <<"elena@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0101">>,
            <<"department">> => <<"Executive Governance">>,
            <<"address">> => <<"14 Mabini St, Quezon City">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => false,
            <<"staffRole">> => <<"none">>,
            <<"monthlySalary">> => 0,
            <<"isDirector">> => true,
            <<"boardRole">> => <<"chair">>,
            <<"shareCapital">> => 85000,
            <<"regularSavings">> => 42000,
            <<"timeDeposit">> => 50000,
            <<"rewardPoints">> => 420,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-01-10T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Founding Assembly">>,
            <<"approvedAt">> => <<"2025-01-10T09:00:00.000Z">>
        },
        #{
            <<"id">> => 2,
            <<"memberCode">> => <<"COOP-2026-002">>,
            <<"name">> => <<"Marco Reyes">>,
            <<"email">> => <<"marco@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0102">>,
            <<"department">> => <<"Credit & Loans Desk">>,
            <<"address">> => <<"88 Rizal Ave, Pasig City">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => true,
            <<"staffRole">> => <<"loan_officer">>,
            <<"monthlySalary">> => 38000,
            <<"isDirector">> => false,
            <<"boardRole">> => <<"none">>,
            <<"shareCapital">> => 45000,
            <<"regularSavings">> => 26500,
            <<"timeDeposit">> => 15000,
            <<"rewardPoints">> => 210,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-02-01T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Elena Santos">>,
            <<"approvedAt">> => <<"2025-02-01T10:00:00.000Z">>
        },
        #{
            <<"id">> => 3,
            <<"memberCode">> => <<"COOP-2026-003">>,
            <<"name">> => <<"Carla Mendoza">>,
            <<"email">> => <<"carla@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0103">>,
            <<"department">> => <<"Operations">>,
            <<"address">> => <<"22 Katipunan Rd, Quezon City">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => false,
            <<"staffRole">> => <<"none">>,
            <<"monthlySalary">> => 0,
            <<"isDirector">> => false,
            <<"boardRole">> => <<"none">>,
            <<"shareCapital">> => 32000,
            <<"regularSavings">> => 19800,
            <<"timeDeposit">> => 10000,
            <<"rewardPoints">> => 185,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-03-14T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Marco Reyes">>,
            <<"approvedAt">> => <<"2025-03-14T11:30:00.000Z">>
        },
        #{
            <<"id">> => 4,
            <<"memberCode">> => <<"COOP-2026-004">>,
            <<"name">> => <<"David Lim">>,
            <<"email">> => <<"david@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0104">>,
            <<"department">> => <<"Treasury & Audit">>,
            <<"address">> => <<"5 Ayala Ext, Makati City">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => true,
            <<"staffRole">> => <<"accountant">>,
            <<"monthlySalary">> => 44000,
            <<"isDirector">> => true,
            <<"boardRole">> => <<"treasurer">>,
            <<"shareCapital">> => 72000,
            <<"regularSavings">> => 54000,
            <<"timeDeposit">> => 40000,
            <<"rewardPoints">> => 340,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-01-15T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Founding Assembly">>,
            <<"approvedAt">> => <<"2025-01-15T09:00:00.000Z">>
        },
        #{
            <<"id">> => 5,
            <<"memberCode">> => <<"COOP-2026-005">>,
            <<"name">> => <<"Sofia Cruz">>,
            <<"email">> => <<"sofia@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0105">>,
            <<"department">> => <<"Coop Mart & Petty Cash">>,
            <<"address">> => <<"41 Shaw Blvd, Mandaluyong">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => true,
            <<"staffRole">> => <<"store_clerk">>,
            <<"monthlySalary">> => 29500,
            <<"isDirector">> => false,
            <<"boardRole">> => <<"none">>,
            <<"shareCapital">> => 28000,
            <<"regularSavings">> => 14200,
            <<"timeDeposit">> => 0,
            <<"rewardPoints">> => 160,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-04-02T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Elena Santos">>,
            <<"approvedAt">> => <<"2025-04-02T12:00:00.000Z">>
        },
        #{
            <<"id">> => 6,
            <<"memberCode">> => <<"COOP-2026-006">>,
            <<"name">> => <<"Ramon Torres">>,
            <<"email">> => <<"ramon@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0106">>,
            <<"department">> => <<"Engineering">>,
            <<"address">> => <<"9 Ortigas Ave, San Juan">>,
            <<"status">> => <<"active">>,
            <<"isEmployee">> => false,
            <<"staffRole">> => <<"none">>,
            <<"monthlySalary">> => 0,
            <<"isDirector">> => true,
            <<"boardRole">> => <<"director">>,
            <<"shareCapital">> => 60000,
            <<"regularSavings">> => 31000,
            <<"timeDeposit">> => 25000,
            <<"rewardPoints">> => 260,
            <<"pledgedShareCapital">> => 0,
            <<"createdAt">> => <<"2025-02-20T09:00:00.000Z">>,
            <<"approvedBy">> => <<"Elena Santos">>,
            <<"approvedAt">> => <<"2025-02-20T10:00:00.000Z">>
        },
        #{
            <<"id">> => 7,
            <<"memberCode">> => <<"COOP-2026-007">>,
            <<"name">> => <<"Lia Navarro">>,
            <<"email">> => <<"lia@coop.local">>,
            <<"passwordHash">> => DemoHash,
            <<"phone">> => <<"0917-555-0107">>,
            <<"department">> => <<"Customer Care">>,
            <<"address">> => <<"77 Taft Ave, Manila">>,
            <<"status">> => <<"pending">>,
            <<"isEmployee">> => false,
            <<"staffRole">> => <<"none">>,
            <<"monthlySalary">> => 0,
            <<"isDirector">> => false,
            <<"boardRole">> => <<"none">>,
            <<"shareCapital">> => 0,
            <<"regularSavings">> => 0,
            <<"timeDeposit">> => 0,
            <<"rewardPoints">> => 0,
            <<"pledgedShareCapital">> => 5000,
            <<"createdAt">> => <<"2026-11-29T14:20:00.000Z">>,
            <<"approvedBy">> => null,
            <<"approvedAt">> => null
        }
    ].

seed_loan_configs() ->
    [
        #{
            <<"id">> => 1,
            <<"code">> => <<"REG">>,
            <<"name">> => <<"Regular Multi-Purpose Loan">>,
            <<"description">> => <<"Flexible member loan for education, home repair, or personal needs.">>,
            <<"interestRateAnnual">> => 12,
            <<"interestMethod">> => <<"diminishing">>,
            <<"minAmount">> => 5000,
            <<"maxAmount">> => 150000,
            <<"minTermMonths">> => 3,
            <<"maxTermMonths">> => 24,
            <<"processingFeePct">> => 2,
            <<"requiredCoMakers">> => 2,
            <<"minShareCapitalRatio">> => 0.25,
            <<"boardApprovalAbove">> => 50000,
            <<"isAppliance">> => false,
            <<"active">> => true
        },
        #{
            <<"id">> => 2,
            <<"code">> => <<"EMG">>,
            <<"name">> => <<"Emergency Assistance Loan">>,
            <<"description">> => <<"Fast-track assistance for medical or urgent family needs.">>,
            <<"interestRateAnnual">> => 6,
            <<"interestMethod">> => <<"flat">>,
            <<"minAmount">> => 2000,
            <<"maxAmount">> => 30000,
            <<"minTermMonths">> => 3,
            <<"maxTermMonths">> => 12,
            <<"processingFeePct">> => 1,
            <<"requiredCoMakers">> => 1,
            <<"minShareCapitalRatio">> => 0.1,
            <<"boardApprovalAbove">> => 25000,
            <<"isAppliance">> => false,
            <<"active">> => true
        },
        #{
            <<"id">> => 3,
            <<"code">> => <<"APP">>,
            <<"name">> => <<"Appliance & Gadget Loan">>,
            <<"description">> => <<"Zero-hassle financing for Coop Mart appliances and laptops.">>,
            <<"interestRateAnnual">> => 10,
            <<"interestMethod">> => <<"flat">>,
            <<"minAmount">> => 5000,
            <<"maxAmount">> => 100000,
            <<"minTermMonths">> => 6,
            <<"maxTermMonths">> => 24,
            <<"processingFeePct">> => 1.5,
            <<"requiredCoMakers">> => 1,
            <<"minShareCapitalRatio">> => 0.15,
            <<"boardApprovalAbove">> => 40000,
            <<"isAppliance">> => true,
            <<"active">> => true
        },
        #{
            <<"id">> => 4,
            <<"code">> => <<"CAL">>,
            <<"name">> => <<"Calamity & Livelihood Loan">>,
            <<"description">> => <<"Low-rate recovery and small-enterprise support for active members.">>,
            <<"interestRateAnnual">> => 4,
            <<"interestMethod">> => <<"diminishing">>,
            <<"minAmount">> => 5000,
            <<"maxAmount">> => 80000,
            <<"minTermMonths">> => 6,
            <<"maxTermMonths">> => 36,
            <<"processingFeePct">> => 0.5,
            <<"requiredCoMakers">> => 1,
            <<"minShareCapitalRatio">> => 0.1,
            <<"boardApprovalAbove">> => 50000,
            <<"isAppliance">> => false,
            <<"active">> => true
        }
    ].

seed_store_products() ->
    [
        #{
            <<"id">> => 1,
            <<"sku">> => <<"APP-REF-230">>,
            <<"name">> => <<"FrostFree Inverter Refrigerator 8.2 cu.ft">>,
            <<"category">> => <<"Appliances">>,
            <<"retailPrice">> => 24990,
            <<"memberPrice">> => 22490,
            <<"stock">> => 8,
            <<"applianceEligible">> => true,
            <<"warrantyMonths">> => 24,
            <<"description">> => <<"Energy-saving dual-cooling inverter refrigerator with tempered glass shelves.">>
        },
        #{
            <<"id">> => 2,
            <<"sku">> => <<"APP-AC-150">>,
            <<"name">> => <<"EcoCool Split-Type Inverter Aircon 1.5HP">>,
            <<"category">> => <<"Appliances">>,
            <<"retailPrice">> => 32500,
            <<"memberPrice">> => 29500,
            <<"stock">> => 6,
            <<"applianceEligible">> => true,
            <<"warrantyMonths">> => 36,
            <<"description">> => <<"Whisper-quiet 1.5HP inverter air conditioner with fast cool mode.">>
        },
        #{
            <<"id">> => 3,
            <<"sku">> => <<"APP-WM-080">>,
            <<"name">> => <<"TurboWash Automatic Washing Machine 8.5kg">>,
            <<"category">> => <<"Appliances">>,
            <<"retailPrice">> => 18500,
            <<"memberPrice">> => 16800,
            <<"stock">> => 10,
            <<"applianceEligible">> => true,
            <<"warrantyMonths">> => 24,
            <<"description">> => <<"Top-load fully automatic washer with tub clean and air-dry spin.">>
        },
        #{
            <<"id">> => 4,
            <<"sku">> => <<"APP-TV-055">>,
            <<"name">> => <<"VisionPlus 55\" 4K UHD Google Smart TV">>,
            <<"category">> => <<"Appliances">>,
            <<"retailPrice">> => 27900,
            <<"memberPrice">> => 24900,
            <<"stock">> => 5,
            <<"applianceEligible">> => true,
            <<"warrantyMonths">> => 24,
            <<"description">> => <<"4K HDR display with Dolby Audio and built-in streaming apps.">>
        },
        #{
            <<"id">> => 5,
            <<"sku">> => <<"TECH-LT-014">>,
            <<"name">> => <<"WorkPro 14\" Ryzen 5 Laptop (16GB / 512GB)">>,
            <<"category">> => <<"Tech & Work">>,
            <<"retailPrice">> => 36900,
            <<"memberPrice">> => 33500,
            <<"stock">> => 7,
            <<"applianceEligible">> => true,
            <<"warrantyMonths">> => 12,
            <<"description">> => <<"Lightweight productivity laptop suitable for work-from-home & students.">>
        },
        #{
            <<"id">> => 6,
            <<"sku">> => <<"GRO-RICE-25">>,
            <<"name">> => <<"Dinorado Premium Rice (25kg Sack)">>,
            <<"category">> => <<"Groceries">>,
            <<"retailPrice">> => 1650,
            <<"memberPrice">> => 1480,
            <<"stock">> => 65,
            <<"applianceEligible">> => false,
            <<"warrantyMonths">> => 0,
            <<"description">> => <<"Fresh harvest aromatic white rice sourced directly from partner farmers.">>
        },
        #{
            <<"id">> => 7,
            <<"sku">> => <<"GRO-OIL-05">>,
            <<"name">> => <<"Coop Harvest Cooking Oil (5L)">>,
            <<"category">> => <<"Groceries">>,
            <<"retailPrice">> => 540,
            <<"memberPrice">> => 485,
            <<"stock">> => 42,
            <<"applianceEligible">> => false,
            <<"warrantyMonths">> => 0,
            <<"description">> => <<"Pure fortified vegetable cooking oil for household kitchens.">>
        },
        #{
            <<"id">> => 8,
            <<"sku">> => <<"HOM-FAN-016">>,
            <<"name">> => <<"BreezeMax DC Inverter Stand Fan 16\"">>,
            <<"category">> => <<"Home & Living">>,
            <<"retailPrice">> => 2890,
            <<"memberPrice">> => 2490,
            <<"stock">> => 18,
            <<"applianceEligible">> => false,
            <<"warrantyMonths">> => 12,
            <<"description">> => <<"12-speed brushless DC stand fan with remote control and timer.">>
        }
    ].

seed_loans(RegCfg) ->
    Quote = compute_quote(RegCfg, 30000, 6, 0),
    Sched0 = build_schedule(Quote, {2026, 9, 1}),
    [S1, S2 | SRest] = Sched0,
    S1Paid = S1#{<<"paid">> => true, <<"paidAt">> => <<"2026-10-01T10:15:00.000Z">>},
    S2Paid = S2#{<<"paid">> => true, <<"paidAt">> => <<"2026-11-01T10:15:00.000Z">>},
    Schedule = [S1Paid, S2Paid | SRest],
    Rem = round2(maps:get(<<"totalPayable">>, Quote) - maps:get(<<"total">>, S1) - maps:get(<<"total">>, S2)),
    [
        #{
            <<"id">> => 1,
            <<"loanNumber">> => <<"LN-2026-0001">>,
            <<"memberId">> => 3,
            <<"memberName">> => <<"Carla Mendoza">>,
            <<"configId">> => 1,
            <<"configCode">> => <<"REG">>,
            <<"configName">> => <<"Regular Multi-Purpose Loan">>,
            <<"isAppliance">> => false,
            <<"applianceProductId">> => null,
            <<"applianceName">> => null,
            <<"orderId">> => null,
            <<"cashPrice">> => 0,
            <<"downPayment">> => 0,
            <<"principal">> => 30000,
            <<"termMonths">> => 6,
            <<"interestRateAnnual">> => 12,
            <<"interestMethod">> => <<"diminishing">>,
            <<"processingFee">> => maps:get(<<"processingFee">>, Quote),
            <<"netProceeds">> => maps:get(<<"netProceeds">>, Quote),
            <<"monthlyPayment">> => maps:get(<<"monthlyPayment">>, Quote),
            <<"totalInterest">> => maps:get(<<"totalInterest">>, Quote),
            <<"totalPayable">> => maps:get(<<"totalPayable">>, Quote),
            <<"remainingBalance">> => Rem,
            <<"purpose">> => <<"Tuition & semester books">>,
            <<"status">> => <<"active">>,
            <<"deliveryStatus">> => null,
            <<"staffReviewedBy">> => <<"Marco Reyes">>,
            <<"boardVotes">> => [],
            <<"rejectionReason">> => null,
            <<"schedule">> => Schedule,
            <<"createdAt">> => <<"2026-08-25T09:30:00.000Z">>,
            <<"disbursedAt">> => <<"2026-09-01T09:00:00.000Z">>
        },
        #{
            <<"id">> => 2,
            <<"loanNumber">> => <<"LN-2026-0002">>,
            <<"memberId">> => 5,
            <<"memberName">> => <<"Sofia Cruz">>,
            <<"configId">> => 3,
            <<"configCode">> => <<"APP">>,
            <<"configName">> => <<"Appliance & Gadget Loan">>,
            <<"isAppliance">> => true,
            <<"applianceProductId">> => 1,
            <<"applianceName">> => <<"FrostFree Inverter Refrigerator 8.2 cu.ft">>,
            <<"orderId">> => 2,
            <<"cashPrice">> => 22490,
            <<"downPayment">> => 2490,
            <<"principal">> => 20000,
            <<"termMonths">> => 12,
            <<"interestRateAnnual">> => 10,
            <<"interestMethod">> => <<"flat">>,
            <<"processingFee">> => 300,
            <<"netProceeds">> => 19700,
            <<"monthlyPayment">> => 1833.33,
            <<"totalInterest">> => 2000,
            <<"totalPayable">> => 22000,
            <<"remainingBalance">> => 22000,
            <<"purpose">> => <<"Appliance Loan: FrostFree Inverter Refrigerator 8.2 cu.ft">>,
            <<"status">> => <<"awaiting_comakers">>,
            <<"deliveryStatus">> => <<"pending_approval">>,
            <<"staffReviewedBy">> => null,
            <<"boardVotes">> => [],
            <<"rejectionReason">> => null,
            <<"schedule">> => [],
            <<"createdAt">> => <<"2026-11-28T11:00:00.000Z">>,
            <<"disbursedAt">> => null
        },
        #{
            <<"id">> => 3,
            <<"loanNumber">> => <<"LN-2026-0003">>,
            <<"memberId">> => 3,
            <<"memberName">> => <<"Carla Mendoza">>,
            <<"configId">> => 1,
            <<"configCode">> => <<"REG">>,
            <<"configName">> => <<"Regular Multi-Purpose Loan">>,
            <<"isAppliance">> => false,
            <<"applianceProductId">> => null,
            <<"applianceName">> => null,
            <<"orderId">> => null,
            <<"cashPrice">> => 0,
            <<"downPayment">> => 0,
            <<"principal">> => 65000,
            <<"termMonths">> => 12,
            <<"interestRateAnnual">> => 12,
            <<"interestMethod">> => <<"diminishing">>,
            <<"processingFee">> => 1300,
            <<"netProceeds">> => 63700,
            <<"monthlyPayment">> => 5775.17,
            <<"totalInterest">> => 4302.04,
            <<"totalPayable">> => 69302.04,
            <<"remainingBalance">> => 69302.04,
            <<"purpose">> => <<"Home solar backup installation">>,
            <<"status">> => <<"pending_board">>,
            <<"deliveryStatus">> => null,
            <<"staffReviewedBy">> => <<"Marco Reyes">>,
            <<"boardVotes">> => [
                #{
                    <<"memberId">> => 1,
                    <<"memberName">> => <<"Elena Santos">>,
                    <<"vote">> => <<"approve">>,
                    <<"note">> => <<"Good standing & ample CBU.">>,
                    <<"votedAt">> => <<"2026-11-30T10:00:00.000Z">>
                }
            ],
            <<"rejectionReason">> => null,
            <<"schedule">> => [],
            <<"createdAt">> => <<"2026-11-27T15:00:00.000Z">>,
            <<"disbursedAt">> => null
        }
    ].

seed_co_maker_requests() ->
    [
        #{
            <<"id">> => 1, <<"loanId">> => 1, <<"loanNumber">> => <<"LN-2026-0001">>,
            <<"borrowerId">> => 3, <<"borrowerName">> => <<"Carla Mendoza">>,
            <<"coMakerId">> => 2, <<"coMakerName">> => <<"Marco Reyes">>,
            <<"guaranteedAmount">> => 15000, <<"status">> => <<"accepted">>,
            <<"note">> => <<"Approved co-maker commitment.">>,
            <<"respondedAt">> => <<"2026-08-26T08:00:00.000Z">>
        },
        #{
            <<"id">> => 2, <<"loanId">> => 1, <<"loanNumber">> => <<"LN-2026-0001">>,
            <<"borrowerId">> => 3, <<"borrowerName">> => <<"Carla Mendoza">>,
            <<"coMakerId">> => 6, <<"coMakerName">> => <<"Ramon Torres">>,
            <<"guaranteedAmount">> => 15000, <<"status">> => <<"accepted">>,
            <<"note">> => <<"Happy to co-make.">>,
            <<"respondedAt">> => <<"2026-08-26T09:15:00.000Z">>
        },
        #{
            <<"id">> => 3, <<"loanId">> => 2, <<"loanNumber">> => <<"LN-2026-0002">>,
            <<"borrowerId">> => 5, <<"borrowerName">> => <<"Sofia Cruz">>,
            <<"coMakerId">> => 3, <<"coMakerName">> => <<"Carla Mendoza">>,
            <<"guaranteedAmount">> => 20000, <<"status">> => <<"pending">>,
            <<"note">> => null,
            <<"respondedAt">> => null
        },
        #{
            <<"id">> => 4, <<"loanId">> => 3, <<"loanNumber">> => <<"LN-2026-0003">>,
            <<"borrowerId">> => 3, <<"borrowerName">> => <<"Carla Mendoza">>,
            <<"coMakerId">> => 2, <<"coMakerName">> => <<"Marco Reyes">>,
            <<"guaranteedAmount">> => 32500, <<"status">> => <<"accepted">>,
            <<"note">> => <<"Verified repayment capacity.">>,
            <<"respondedAt">> => <<"2026-11-28T09:00:00.000Z">>
        },
        #{
            <<"id">> => 5, <<"loanId">> => 3, <<"loanNumber">> => <<"LN-2026-0003">>,
            <<"borrowerId">> => 3, <<"borrowerName">> => <<"Carla Mendoza">>,
            <<"coMakerId">> => 4, <<"coMakerName">> => <<"David Lim">>,
            <<"guaranteedAmount">> => 32500, <<"status">> => <<"accepted">>,
            <<"note">> => <<"CBU ratio verified.">>,
            <<"respondedAt">> => <<"2026-11-28T11:30:00.000Z">>
        }
    ].

seed_store_orders() ->
    [
        #{
            <<"id">> => 1,
            <<"orderNumber">> => <<"ORD-2026-001">>,
            <<"memberId">> => 3,
            <<"memberName">> => <<"Carla Mendoza">>,
            <<"items">> => [
                #{<<"productId">> => 6, <<"name">> => <<"Dinorado Premium Rice (25kg Sack)">>, <<"qty">> => 2, <<"unitPrice">> => 1480, <<"subtotal">> => 2960, <<"applianceEligible">> => false},
                #{<<"productId">> => 7, <<"name">> => <<"Coop Harvest Cooking Oil (5L)">>, <<"qty">> => 1, <<"unitPrice">> => 485, <<"subtotal">> => 485, <<"applianceEligible">> => false}
            ],
            <<"totalAmount">> => 3445,
            <<"paymentMethod">> => <<"savings_deduct">>,
            <<"fulfillmentType">> => <<"pickup">>,
            <<"deliveryAddress">> => <<"Coop Mart Counter">>,
            <<"status">> => <<"completed">>,
            <<"loanId">> => null,
            <<"createdAt">> => <<"2026-11-15T10:30:00.000Z">>
        },
        #{
            <<"id">> => 2,
            <<"orderNumber">> => <<"ORD-2026-002">>,
            <<"memberId">> => 5,
            <<"memberName">> => <<"Sofia Cruz">>,
            <<"items">> => [
                #{<<"productId">> => 1, <<"name">> => <<"FrostFree Inverter Refrigerator 8.2 cu.ft">>, <<"qty">> => 1, <<"unitPrice">> => 22490, <<"subtotal">> => 22490, <<"applianceEligible">> => true}
            ],
            <<"totalAmount">> => 22490,
            <<"paymentMethod">> => <<"appliance_loan">>,
            <<"fulfillmentType">> => <<"delivery">>,
            <<"deliveryAddress">> => <<"41 Shaw Blvd, Mandaluyong">>,
            <<"status">> => <<"awaiting_loan_approval">>,
            <<"loanId">> => 2,
            <<"createdAt">> => <<"2026-11-28T11:00:00.000Z">>
        }
    ].

seed_petty_cash_vouchers() ->
    [
        #{
            <<"id">> => 1, <<"voucherNo">> => <<"PCV-2026-011">>,
            <<"requestedById">> => 2, <<"requestedByName">> => <<"Marco Reyes">>,
            <<"payee">> => <<"Metro Office Depot">>, <<"category">> => <<"Office Supplies">>,
            <<"purpose">> => <<"Loan voucher forms, thermal paper rolls, and toner">>,
            <<"amount">> => 3200, <<"actualSpent">> => 3150, <<"receiptRef">> => <<"OR-88412">>,
            <<"status">> => <<"liquidated">>, <<"approvedBy">> => <<"David Lim">>,
            <<"createdAt">> => <<"2026-11-10T09:00:00.000Z">>,
            <<"updatedAt">> => <<"2026-11-11T15:00:00.000Z">>
        },
        #{
            <<"id">> => 2, <<"voucherNo">> => <<"PCV-2026-012">>,
            <<"requestedById">> => 5, <<"requestedByName">> => <<"Sofia Cruz">>,
            <<"payee">> => <<"QuickFix Logistics">>, <<"category">> => <<"Delivery Fuel">>,
            <<"purpose">> => <<"Appliance van fuel & toll for member deliveries">>,
            <<"amount">> => 3400, <<"actualSpent">> => null, <<"receiptRef">> => <<"TMP-9920">>,
            <<"status">> => <<"disbursed">>, <<"approvedBy">> => <<"David Lim">>,
            <<"createdAt">> => <<"2026-11-24T13:20:00.000Z">>,
            <<"updatedAt">> => <<"2026-11-24T14:00:00.000Z">>
        },
        #{
            <<"id">> => 3, <<"voucherNo">> => <<"PCV-2026-013">>,
            <<"requestedById">> => 5, <<"requestedByName">> => <<"Sofia Cruz">>,
            <<"payee">> => <<"Bayanihan Catering">>, <<"category">> => <<"Board Meeting">>,
            <<"purpose">> => <<"Refreshments for December Board & Credit Committee review">>,
            <<"amount">> => 2400, <<"actualSpent">> => null, <<"receiptRef">> => <<"EST-104">>,
            <<"status">> => <<"requested">>, <<"approvedBy">> => null,
            <<"createdAt">> => <<"2026-12-01T09:10:00.000Z">>,
            <<"updatedAt">> => <<"2026-12-01T09:10:00.000Z">>
        }
    ].

seed_petty_cash_replenishments() ->
    [
        #{
            <<"id">> => 1,
            <<"amount">> => 12000,
            <<"byName">> => <<"David Lim">>,
            <<"note">> => <<"November mid-month replenishment">>,
            <<"createdAt">> => <<"2026-11-05T16:00:00.000Z">>
        }
    ].

seed_board_resolutions() ->
    [
        #{
            <<"id">> => 1,
            <<"code">> => <<"RES-2026-01">>,
            <<"title">> => <<"Adopt 4.5% Annual Share Capital Dividend Target">>,
            <<"category">> => <<"Dividends & Savings">>,
            <<"summary">> => <<"Authorize Treasurer to target a 4.5% annual share capital dividend and 2.5% regular savings interest rate for year-end distribution.">>,
            <<"proposedBy">> => <<"David Lim">>,
            <<"status">> => <<"passed">>,
            <<"votes">> => [
                #{<<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"vote">> => <<"approve">>, <<"remark">> => <<"Supports member retention.">>, <<"votedAt">> => <<"2026-11-12T10:00:00.000Z">>},
                #{<<"memberId">> => 4, <<"memberName">> => <<"David Lim">>, <<"vote">> => <<"approve">>, <<"remark">> => <<"Covered by net surplus.">>, <<"votedAt">> => <<"2026-11-12T10:05:00.000Z">>},
                #{<<"memberId">> => 6, <<"memberName">> => <<"Ramon Torres">>, <<"vote">> => <<"approve">>, <<"remark">> => <<"Concur.">>, <<"votedAt">> => <<"2026-11-12T10:20:00.000Z">>}
            ],
            <<"createdAt">> => <<"2026-11-11T09:00:00.000Z">>
        },
        #{
            <<"id">> => 2,
            <<"code">> => <<"RES-2026-02">>,
            <<"title">> => <<"Increase Petty Cash Fund Ceiling from ₱25,000 to ₱35,000"/utf8>>,
            <<"category">> => <<"Treasury & Petty Cash">>,
            <<"summary">> => <<"Expand revolving petty cash fund ceiling to accommodate higher Coop Mart delivery volume.">>,
            <<"proposedBy">> => <<"Elena Santos">>,
            <<"status">> => <<"open">>,
            <<"votes">> => [
                #{<<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"vote">> => <<"approve">>, <<"remark">> => <<"Necessary for Q4 delivery volume.">>, <<"votedAt">> => <<"2026-11-29T09:30:00.000Z">>}
            ],
            <<"createdAt">> => <<"2026-11-29T09:00:00.000Z">>
        },
        #{
            <<"id">> => 3,
            <<"code">> => <<"RES-2026-03">>,
            <<"title">> => <<"Approve 2026 General Assembly Raffle Budget (₱60,000)"/utf8>>,
            <<"category">> => <<"Member Engagement">>,
            <<"summary">> => <<"Allocate ₱60,000 from Member Welfare Reserve for prizes in the Annual General Assembly Grand Raffle."/utf8>>,
            <<"proposedBy">> => <<"Ramon Torres">>,
            <<"status">> => <<"open">>,
            <<"votes">> => [
                #{<<"memberId">> => 6, <<"memberName">> => <<"Ramon Torres">>, <<"vote">> => <<"approve">>, <<"remark">> => <<"Boosts savings & store patronage.">>, <<"votedAt">> => <<"2026-11-30T11:00:00.000Z">>}
            ],
            <<"createdAt">> => <<"2026-11-30T10:45:00.000Z">>
        }
    ].

seed_raffles() ->
    [
        #{
            <<"id">> => 1,
            <<"title">> => <<"Annual General Assembly Grand Raffle 2026">>,
            <<"description">> => <<"Every ₱5,000 in Share Capital or Savings earns 1 official raffle stub!"/utf8>>,
            <<"drawDate">> => <<"2026-12-20">>,
            <<"status">> => <<"open">>,
            <<"prizes">> => [
                #{<<"tier">> => <<"Grand Prize">>, <<"prizeName">> => <<"55\" 4K UHD Google Smart TV">>, <<"winnerTicketNo">> => null, <<"winnerMemberId">> => null, <<"winnerName">> => null, <<"drawnAt">> => null},
                #{<<"tier">> => <<"2nd Prize">>, <<"prizeName">> => <<"₱15,000 Savings Credit"/utf8>>, <<"winnerTicketNo">> => null, <<"winnerMemberId">> => null, <<"winnerName">> => null, <<"drawnAt">> => null},
                #{<<"tier">> => <<"3rd Prize">>, <<"prizeName">> => <<"Coop Mart ₱5,000 Grocery Basket"/utf8>>, <<"winnerTicketNo">> => null, <<"winnerMemberId">> => null, <<"winnerName">> => null, <<"drawnAt">> => null}
            ],
            <<"tickets">> => [
                #{<<"id">> => 1, <<"ticketNo">> => <<"GA26-0001">>, <<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"reason">> => <<"Share Capital Loyalty">>, <<"issuedAt">> => <<"2026-11-20T09:00:00.000Z">>},
                #{<<"id">> => 2, <<"ticketNo">> => <<"GA26-0002">>, <<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"reason">> => <<"Share Capital Loyalty">>, <<"issuedAt">> => <<"2026-11-20T09:00:00.000Z">>},
                #{<<"id">> => 3, <<"ticketNo">> => <<"GA26-0003">>, <<"memberId">> => 2, <<"memberName">> => <<"Marco Reyes">>, <<"reason">> => <<"Early Bird Member">>, <<"issuedAt">> => <<"2026-11-20T09:05:00.000Z">>},
                #{<<"id">> => 4, <<"ticketNo">> => <<"GA26-0004">>, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"reason">> => <<"Store Patronage">>, <<"issuedAt">> => <<"2026-11-20T09:10:00.000Z">>},
                #{<<"id">> => 5, <<"ticketNo">> => <<"GA26-0005">>, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"reason">> => <<"On-Time Loan Payor">>, <<"issuedAt">> => <<"2026-11-20T09:12:00.000Z">>},
                #{<<"id">> => 6, <<"ticketNo">> => <<"GA26-0006">>, <<"memberId">> => 4, <<"memberName">> => <<"David Lim">>, <<"reason">> => <<"Share Capital Loyalty">>, <<"issuedAt">> => <<"2026-11-20T09:15:00.000Z">>},
                #{<<"id">> => 7, <<"ticketNo">> => <<"GA26-0007">>, <<"memberId">> => 5, <<"memberName">> => <<"Sofia Cruz">>, <<"reason">> => <<"Staff Welfare Bonus">>, <<"issuedAt">> => <<"2026-11-20T09:20:00.000Z">>},
                #{<<"id">> => 8, <<"ticketNo">> => <<"GA26-0008">>, <<"memberId">> => 6, <<"memberName">> => <<"Ramon Torres">>, <<"reason">> => <<"Share Capital Loyalty">>, <<"issuedAt">> => <<"2026-11-20T09:25:00.000Z">>}
            ]
        },
        #{
            <<"id">> => 2,
            <<"title">> => <<"Mid-Year Savers Loyalty Draw">>,
            <<"description">> => <<"Mid-year appreciation draw for active savers with zero late loan payments.">>,
            <<"drawDate">> => <<"2026-07-15">>,
            <<"status">> => <<"completed">>,
            <<"prizes">> => [
                #{<<"tier">> => <<"1st Prize">>, <<"prizeName">> => <<"₱10,000 Time Deposit Boost"/utf8>>, <<"winnerTicketNo">> => <<"MY26-0004">>, <<"winnerMemberId">> => 3, <<"winnerName">> => <<"Carla Mendoza">>, <<"drawnAt">> => <<"2026-07-15T16:00:00.000Z">>},
                #{<<"tier">> => <<"2nd Prize">>, <<"prizeName">> => <<"BreezeMax DC Inverter Stand Fan">>, <<"winnerTicketNo">> => <<"MY26-0002">>, <<"winnerMemberId">> => 2, <<"winnerName">> => <<"Marco Reyes">>, <<"drawnAt">> => <<"2026-07-15T16:05:00.000Z">>}
            ],
            <<"tickets">> => [
                #{<<"id">> => 1, <<"ticketNo">> => <<"MY26-0001">>, <<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"reason">> => <<"Mid-Year Saver">>, <<"issuedAt">> => <<"2026-07-01T09:00:00.000Z">>},
                #{<<"id">> => 2, <<"ticketNo">> => <<"MY26-0002">>, <<"memberId">> => 2, <<"memberName">> => <<"Marco Reyes">>, <<"reason">> => <<"Mid-Year Saver">>, <<"issuedAt">> => <<"2026-07-01T09:00:00.000Z">>},
                #{<<"id">> => 3, <<"ticketNo">> => <<"MY26-0003">>, <<"memberId">> => 6, <<"memberName">> => <<"Ramon Torres">>, <<"reason">> => <<"Mid-Year Saver">>, <<"issuedAt">> => <<"2026-07-01T09:00:00.000Z">>},
                #{<<"id">> => 4, <<"ticketNo">> => <<"MY26-0004">>, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"reason">> => <<"Mid-Year Saver">>, <<"issuedAt">> => <<"2026-07-01T09:00:00.000Z">>}
            ]
        }
    ].

seed_savings_txns() ->
    [
        #{<<"id">> => 1, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"accountType">> => <<"share_capital">>, <<"txnType">> => <<"deposit">>, <<"amount">> => 32000, <<"balanceAfter">> => 32000, <<"reference">> => <<"CBU-INIT">>, <<"note">> => <<"Initial & monthly CBU buildup">>, <<"createdAt">> => <<"2026-08-01T09:00:00.000Z">>},
        #{<<"id">> => 2, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"accountType">> => <<"regular_savings">>, <<"txnType">> => <<"loan_disbursement">>, <<"amount">> => 29400, <<"balanceAfter">> => 29400, <<"reference">> => <<"LN-2026-0001">>, <<"note">> => <<"Net proceeds credited (fee ₱600)"/utf8>>, <<"createdAt">> => <<"2026-09-01T09:00:00.000Z">>},
        #{<<"id">> => 3, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"accountType">> => <<"regular_savings">>, <<"txnType">> => <<"loan_repayment">>, <<"amount">> => -5176.45, <<"balanceAfter">> => 24223.55, <<"reference">> => <<"LN-2026-0001">>, <<"note">> => <<"Installment #1 payment from savings">>, <<"createdAt">> => <<"2026-10-01T10:15:00.000Z">>},
        #{<<"id">> => 4, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"accountType">> => <<"regular_savings">>, <<"txnType">> => <<"loan_repayment">>, <<"amount">> => -5176.45, <<"balanceAfter">> => 19047.1, <<"reference">> => <<"LN-2026-0001">>, <<"note">> => <<"Installment #2 payment from savings">>, <<"createdAt">> => <<"2026-11-01T10:15:00.000Z">>},
        #{<<"id">> => 5, <<"memberId">> => 3, <<"memberName">> => <<"Carla Mendoza">>, <<"accountType">> => <<"regular_savings">>, <<"txnType">> => <<"store_purchase">>, <<"amount">> => -3445, <<"balanceAfter">> => 19800, <<"reference">> => <<"ORD-2026-001">>, <<"note">> => <<"Coop Mart rice & cooking oil">>, <<"createdAt">> => <<"2026-11-15T10:30:00.000Z">>},
        #{<<"id">> => 6, <<"memberId">> => 1, <<"memberName">> => <<"Elena Santos">>, <<"accountType">> => <<"share_capital">>, <<"txnType">> => <<"deposit">>, <<"amount">> => 85000, <<"balanceAfter">> => 85000, <<"reference">> => <<"CBU-2026">>, <<"note">> => <<"Share capital contributions">>, <<"createdAt">> => <<"2026-10-10T09:00:00.000Z">>},
        #{<<"id">> => 7, <<"memberId">> => 2, <<"memberName">> => <<"Marco Reyes">>, <<"accountType">> => <<"regular_savings">>, <<"txnType">> => <<"deposit">>, <<"amount">> => 26500, <<"balanceAfter">> => 26500, <<"reference">> => <<"SAV-2026">>, <<"note">> => <<"Payroll savings allocation">>, <<"createdAt">> => <<"2026-11-05T09:00:00.000Z">>}
    ].

seed_audit_logs() ->
    [
        #{<<"id">> => 1, <<"actorName">> => <<"Elena Santos">>, <<"action">> => <<"BOARD_RESOLUTION">>, <<"target">> => <<"RES-2026-01">>, <<"detail">> => <<"Passed 4.5% dividend target resolution">>, <<"createdAt">> => <<"2026-11-12T10:20:00.000Z">>},
        #{<<"id">> => 2, <<"actorName">> => <<"Marco Reyes">>, <<"action">> => <<"LOAN_REVIEW">>, <<"target">> => <<"LN-2026-0003">>, <<"detail">> => <<"Endorsed ₱65,000 loan to Board for approval"/utf8>>, <<"createdAt">> => <<"2026-11-29T16:10:00.000Z">>},
        #{<<"id">> => 3, <<"actorName">> => <<"Lia Navarro">>, <<"action">> => <<"MEMBER_SIGNUP">>, <<"target">> => <<"COOP-2026-007">>, <<"detail">> => <<"New membership application submitted">>, <<"createdAt">> => <<"2026-11-29T14:20:00.000Z">>}
    ].

%% Internal quote & schedule helpers for seeding LN-2026-0001 identically to phpeir
round2(N) ->
    R = round(N * 100.0) / 100.0,
    T = trunc(R),
    case R == T of
        true -> T;
        false -> R
    end.

compute_quote(Cfg, Principal, TermMonths, DownPayment) ->
    Financed = max(0, round2(Principal)),
    Months = max(1, round(TermMonths)),
    AnnualRate = maps:get(<<"interestRateAnnual">>, Cfg) / 100.0,
    ProcFee = round2(Financed * (maps:get(<<"processingFeePct">>, Cfg) / 100.0)),
    NetProceeds = round2(Financed - ProcFee),
    Method = maps:get(<<"interestMethod">>, Cfg),
    {Monthly, TotalInt} = case Method of
        <<"flat">> ->
            TI = round2(Financed * AnnualRate * (Months / 12.0)),
            MP = round2((Financed + TI) / Months),
            {MP, TI};
        _ ->
            R = AnnualRate / 12.0,
            case R == 0.0 of
                true ->
                    {round2(Financed / Months), 0};
                false ->
                    Factor = math:pow(1.0 + R, Months),
                    MP = round2((Financed * R * Factor) / (Factor - 1.0)),
                    TI = round2(MP * Months - Financed),
                    {MP, TI}
            end
    end,
    TotalPayable = round2(Financed + TotalInt),
    #{
        <<"principal">> => Financed,
        <<"downPayment">> => round2(DownPayment),
        <<"termMonths">> => Months,
        <<"interestRateAnnual">> => maps:get(<<"interestRateAnnual">>, Cfg),
        <<"interestMethod">> => Method,
        <<"processingFee">> => ProcFee,
        <<"netProceeds">> => NetProceeds,
        <<"monthlyPayment">> => Monthly,
        <<"totalInterest">> => TotalInt,
        <<"totalPayable">> => TotalPayable
    }.

build_schedule(Quote, {Y, M, D}) ->
    Months = maps:get(<<"termMonths">>, Quote),
    Principal = maps:get(<<"principal">>, Quote),
    R = (maps:get(<<"interestRateAnnual">>, Quote) / 100.0) / 12.0,
    Method = maps:get(<<"interestMethod">>, Quote),
    TotalInt = maps:get(<<"totalInterest">>, Quote),
    Monthly = maps:get(<<"monthlyPayment">>, Quote),
    build_sched_loop(1, Months, Principal, Principal, R, Method, TotalInt, Monthly, {Y, M, D}, []).

build_sched_loop(I, Months, _OrigPrin, _Rem, _R, _Method, _TotalInt, _Monthly, _Start, Acc) when I > Months ->
    lists:reverse(Acc);
build_sched_loop(I, Months, OrigPrin, Rem, R, Method, TotalInt, Monthly, {Y, M, D} = Start, Acc) ->
    DueDate = add_months_iso(Y, M, D, I),
    {IntP, PrinP} = case Method of
        <<"flat">> ->
            IP = round2(TotalInt / Months),
            PP = case I =:= Months of true -> round2(Rem); false -> round2(OrigPrin / Months) end,
            {IP, PP};
        _ ->
            IP = round2(Rem * R),
            PP = case I =:= Months of true -> round2(Rem); false -> round2(Monthly - IP) end,
            {IP, PP}
    end,
    NextRem = max(0, round2(Rem - PrinP)),
    Row = #{
        <<"installment">> => I,
        <<"dueDate">> => DueDate,
        <<"principal">> => PrinP,
        <<"interest">> => IntP,
        <<"total">> => round2(PrinP + IntP),
        <<"balanceAfter">> => NextRem,
        <<"paid">> => false,
        <<"paidAt">> => null
    },
    build_sched_loop(I + 1, Months, OrigPrin, NextRem, R, Method, TotalInt, Monthly, Start, [Row | Acc]).

add_months_iso(Y, M, D, Add) ->
    TotalM = (M - 1) + Add,
    NY = Y + (TotalM div 12),
    NM = (TotalM rem 12) + 1,
    MaxD = calendar:last_day_of_the_month(NY, NM),
    ND = min(D, MaxD),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [NY, NM, ND])).
