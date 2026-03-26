import streamlit as st
import sqlite3
import pandas as pd
import altair as alt
from datetime import datetime

DB_NAME = "la_radio_songs.db"
LOG_FILE = "radio_scanner_errors.log"

# --- DATABASE HELPERS ---
def run_query(query, params=()):
    with sqlite3.connect(DB_NAME) as conn:
        return pd.read_sql_query(query, conn, params=params)

def execute_db(query, params=()):
    with sqlite3.connect(DB_NAME) as conn:
        conn.execute(query, params)
        conn.commit()

st.set_page_config(page_title="LA Radio Monitor", layout="wide")
st.title("📻 LA FM Radio RDS Monitor")

# --- SIDEBAR: BLACKLIST ---
st.sidebar.header("🚫 Filter Management")

# Station Overrides
with st.sidebar.expander(" Station Name Overrides"):
    stations_list = run_query("SELECT freq, name FROM active_stations ORDER BY freq ASC")
    if not stations_list.empty:
        options = {f"{r['freq']}": f"{r['freq']} ({r['name']})" for _, r in stations_list.iterrows()}
        target_f = st.selectbox("Freq:", options.keys(), format_func=lambda x: options[x])
        new_name = st.text_input("New Name (e.g. 'K-EARTH')")
        if st.button("Save Override"):
            execute_db("INSERT OR REPLACE INTO overrides VALUES (?, ?)", (target_f, new_name))
            st.rerun()

with st.sidebar.form("add_bl", clear_on_submit=True):
    new_term = st.text_input("Add Keyword").strip()
    if st.form_submit_button("Add") and new_term:
        execute_db("INSERT OR IGNORE INTO blacklist (term) VALUES (?)", (new_term,))

if st.sidebar.button(" CLEAR ALL BLACKLIST", type="primary"):
    execute_db("DELETE FROM blacklist")
    st.rerun()

# --- NOW PLAYING ---
st.header("🎵 Currently Playing")
now_playing_query = """
    SELECT station_name, artist, title, timestamp 
    FROM songs 
    WHERE timestamp > datetime('now', '-30 minutes')
    AND NOT EXISTS (SELECT 1 FROM blacklist WHERE (songs.artist || ' ' || songs.title) LIKE '%' || term || '%')
    GROUP BY station_name HAVING timestamp = MAX(timestamp)
    ORDER BY station_name ASC
"""
now_playing_df = run_query(now_playing_query)

if not now_playing_df.empty:
    cols = st.columns(3)
    for idx, row in now_playing_df.iterrows():
        with cols[idx % 3]:
            with st.container(border=True):
                st.subheader(row['station_name'])
                st.write(f"**{row['title']}**")
                st.caption(f"by {row['artist']}")
                if st.button("🚫 Block", key=f"bl_{row['station_name']}"):
                    execute_db("INSERT OR IGNORE INTO blacklist (term) VALUES (?)", (f"{row['artist']} - {row['title']}",))
                    st.rerun()

# --- TOP 10 WITH STATION BREAKDOWN ---
st.divider()
st.header("📅 Top 10 Hits")
col1, col2, col3 = st.columns(3)

def get_bot_10(days):
    return f"""
        SELECT artist, title, COUNT(*) as plays, GROUP_CONCAT(DISTINCT station_name) as stations
        FROM songs WHERE timestamp > datetime('now', '-{int(days)} days')
        AND NOT EXISTS (SELECT 1 FROM blacklist WHERE (artist || ' ' || title) LIKE '%' || term || '%')
        GROUP BY artist, title ORDER BY plays ASC LIMIT 10
    """

def get_top_10(days):
    return f"""
        SELECT artist, title, COUNT(*) as plays, GROUP_CONCAT(DISTINCT station_name) as stations
        FROM songs WHERE timestamp > datetime('now', '-{int(days)} days')
        AND NOT EXISTS (SELECT 1 FROM blacklist WHERE (artist || ' ' || title) LIKE '%' || term || '%')
        GROUP BY artist, title ORDER BY plays DESC limit 10
    """

col1.subheader("Daily")
col1.table(run_query(get_top_10(1)))
col2.subheader("Bottom")
col2.table(run_query(get_bot_10(1)))
col3.subheader("Weekly")
col3.table(run_query(get_top_10(7)))

# --- TIME-OF-DAY HEATMAP ---
st.divider()
st.header(" Activity Heatmap (Last 24h)")
heatmap_query = """
    SELECT station_name, strftime('%H', timestamp) as hour, COUNT(*) as count
    FROM songs WHERE timestamp > datetime('now', '-1 day')
    AND NOT EXISTS (SELECT 1 FROM blacklist WHERE (artist || ' ' || title) LIKE '%' || term || '%')
    GROUP BY station_name, hour
"""
heatmap_df = run_query(heatmap_query)

if not heatmap_df.empty:
    heatmap = alt.Chart(heatmap_df).mark_rect().encode(
        x=alt.X('hour:O', title='Hour of Day (24h)'),
        y=alt.Y('station_name:N', title='Station'),
        color=alt.Color('count:Q', scale=alt.Scale(scheme='reds'), title='Captures'),
        tooltip=['station_name', 'hour', 'count']
    ).properties(height=400)
    st.altair_chart(heatmap, width='stretch')

# --- SYSTEM LOGS ---
st.divider()
st.subheader("🛠️ System Log")
try:
    with open(LOG_FILE, "r") as f:
        st.code("".join(f.readlines()[-10:]))
except FileNotFoundError:
    st.info("No log found.")
