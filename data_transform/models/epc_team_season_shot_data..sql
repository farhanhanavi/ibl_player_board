{{
    config(
            materialized = 'table',
            alias        = 'epc_team_season_shot_data'
        )
}}

/*
  epc_team_season_shot_data
  -------------------------
  Layer  : mart
  Spec   : specs/epc_metrics_spec.yml -> team_shot_zones
  Source : epc_player_shot_data (every shot, with shot_zone)
           + epc_team_level_data (games per team)
           + epc_team_profile (team_id, team_abr)
  Grain  : one row per team per season x 6 zone rows (zone_order 0 = All Shots, 1-5 = zones),
           zeros kept where the team took no shot, plus 6 LEAGUE rows per season
           (team_id = 'LEAGUE', team_name = 'League Average').
  Shots  : ALL shots of the team, also the ones whose player_id is NULL, so All Shots FGA = box-score FGA.
  League : LEAGUE rows sum every team's shots (no qualification: every team plays its full schedule).
  Metrics: the three dashboard filters, each with the LEAGUE value, the difference and a rank:
           frequency       = fga_share_pct = 100 x zone fga / All Shots fga
           accuracy        = fg_pct        = 100 x fgm / fga (NULL when fga = 0)
           points per shot = pts_per_shot  = pts / fga (made 2pt x 2 + made 3pt x 3; free throws excluded)
           fga_per_game    = fga / games   (LEAGUE: per team-game)
  Rank   : 1 = highest value among teams for the same season x zone; NULL on LEAGUE rows.
           Frequency is neutral (style), so its rank only says who shoots there most.
  Feeds  : team shooting chart (replaces the team numbers rebuilt from epc_player_shot_season_data)
*/

WITH zones AS (

    SELECT *
    FROM (VALUES
        (0, 'All Shots'),
        (1, 'Restricted Area'),
        (2, 'Paint Area'),
        (3, 'Midrange'),
        (4, 'Corner 3'),
        (5, 'ATB')
    ) AS z (zone_order, shot_zone)

),
teams AS (

    -- one row per team per season; games = team-match rows
    SELECT
        t.game_season,
        tp.team_id,
        MAX(tp.team_abr)                        AS team_abr,       -- display label only, not a key
        MAX(tp.team_name)                       AS team_name,
        COUNT(*)                                AS games
    FROM
        {{ ref('epc_team_level_data') }} t
        -- dbt_schema.epc_team_level_data t
    LEFT JOIN
        {{ ref('epc_team_profile') }} tp
        -- dbt_schema.epc_team_profile tp
        ON LOWER(tp.team_name) = LOWER(TRIM(t.team_name))
    GROUP BY
        t.game_season, tp.team_id

),
team_zone AS (

    -- season totals per team x zone; GROUPING SETS adds the 'All Shots' row
    SELECT
        s.game_season,
        tp.team_id,
        CASE WHEN GROUPING(s.shot_zone) = 1 THEN 'All Shots' ELSE s.shot_zone END    AS shot_zone,
        COUNT(*)                                                                     AS fga,
        SUM(CASE WHEN s.is_made THEN 1 ELSE 0 END)                                   AS fgm,
        SUM(CASE WHEN s.is_made AND s.shot_type = '3pt' THEN 3
                 WHEN s.is_made                         THEN 2
                 ELSE 0 END)                                                         AS pts
    FROM
        {{ ref('epc_player_shot_data') }} s
        -- dbt_schema.epc_player_shot_data s
    LEFT JOIN
        {{ ref('epc_team_profile') }} tp
        -- dbt_schema.epc_team_profile tp
        ON LOWER(tp.team_name) = LOWER(TRIM(s.team_name))
    GROUP BY
        GROUPING SETS ((s.game_season, tp.team_id, s.shot_zone), (s.game_season, tp.team_id))

),
team_grid AS (

    -- every team gets all 6 rows, 0 where it took no shot from that zone
    SELECT
        t.game_season,
        t.team_id,
        'team'                                  AS row_type,
        t.team_abr,
        t.team_name,
        t.games,
        z.zone_order,
        z.shot_zone,
        COALESCE(tz.fga, 0)                     AS fga,
        COALESCE(tz.fgm, 0)                     AS fgm,
        COALESCE(tz.pts, 0)                     AS pts
    FROM
        teams t
    CROSS JOIN
        zones z
    LEFT JOIN
        team_zone tz
        ON  tz.game_season = t.game_season
        AND tz.team_id     = t.team_id
        AND tz.shot_zone   = z.shot_zone

),
league AS (

    SELECT
        game_season,
        'LEAGUE'                                AS team_id,
        'league'                                AS row_type,
        'LEAGUE'                                AS team_abr,
        'League Average'                        AS team_name,
        SUM(games)                              AS games,          -- team-games
        zone_order,
        shot_zone,
        SUM(fga)                                AS fga,
        SUM(fgm)                                AS fgm,
        SUM(pts)                                AS pts
    FROM
        team_grid
    GROUP BY
        game_season, zone_order, shot_zone

),
stacked AS (

    SELECT * FROM team_grid
    UNION ALL
    SELECT * FROM league

),
metrics AS (

    SELECT
        st.*,
        ROUND(st.fga::NUMERIC / NULLIF(st.games, 0), 1)                                           AS fga_per_game,   -- LEAGUE: per team-game
        ROUND(100.0 * st.fga / NULLIF(MAX(CASE WHEN st.zone_order = 0 THEN st.fga END)
                                      OVER (PARTITION BY st.game_season, st.team_id), 0), 1)      AS fga_share_pct,  -- frequency; All Shots = 100
        ROUND(100.0 * st.fgm / NULLIF(st.fga, 0), 1)                                              AS fg_pct,         -- accuracy; NULL when fga = 0
        ROUND(st.pts::NUMERIC / NULLIF(st.fga, 0), 3)                                             AS pts_per_shot    -- points per shot
    FROM
        stacked st

),
final_data AS (

    SELECT
        m.game_season,
        m.team_id,
        m.row_type,
        m.team_abr,
        m.team_name,
        m.games,
        m.zone_order,
        m.shot_zone,
        m.fga,
        m.fgm,
        m.pts,
        m.fga_per_game,
        m.fga_share_pct,
        m.fg_pct,
        m.pts_per_shot,

        -- LEAGUE value for the same zone
        lg.fga_per_game                                             AS league_fga_per_game,
        lg.fga_share_pct                                            AS league_fga_share_pct,
        lg.fg_pct                                                   AS league_fg_pct,
        lg.pts_per_shot                                             AS league_pts_per_shot,

        -- team minus LEAGUE
        ROUND(m.fga_per_game  - lg.fga_per_game, 1)                 AS fga_per_game_diff_vs_league,
        ROUND(m.fga_share_pct - lg.fga_share_pct, 1)                AS fga_share_diff_vs_league,
        ROUND(m.fg_pct        - lg.fg_pct, 1)                       AS fg_pct_diff_vs_league,        -- NULL when fga = 0
        ROUND(m.pts_per_shot  - lg.pts_per_shot, 3)                 AS pts_per_shot_diff_vs_league,

        -- rank among teams (1 = highest); NULL on LEAGUE rows
        CASE WHEN m.row_type = 'team' THEN
            RANK() OVER (PARTITION BY m.game_season, m.shot_zone, m.row_type ORDER BY m.fga_share_pct DESC NULLS LAST)
        END                                                         AS fga_share_rank,
        CASE WHEN m.row_type = 'team' THEN
            RANK() OVER (PARTITION BY m.game_season, m.shot_zone, m.row_type ORDER BY m.fg_pct DESC NULLS LAST)
        END                                                         AS fg_pct_rank,
        CASE WHEN m.row_type = 'team' THEN
            RANK() OVER (PARTITION BY m.game_season, m.shot_zone, m.row_type ORDER BY m.pts_per_shot DESC NULLS LAST)
        END                                                         AS pts_per_shot_rank,
        CASE WHEN m.row_type = 'team' THEN
            COUNT(*) OVER (PARTITION BY m.game_season, m.shot_zone, m.row_type)
        END                                                         AS teams_in_league
    FROM
        metrics m
    LEFT JOIN
        metrics lg
        ON  lg.game_season = m.game_season
        AND lg.shot_zone   = m.shot_zone
        AND lg.row_type    = 'league'

)
SELECT
    *
FROM
    final_data