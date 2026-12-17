import os
import pymysql
from flask import Flask, jsonify, request

'''
glossary:
- L_ListingID = the listing's ID
- L_City = city
- L_Keyword2 = number of bedrooms
- LM_Dec_3 = number of bathrooms
- LM_Int2_3 = approx. finished square footage
- L_SystemPrice = list price
- L_Status = listing status (Active, Pending, etc.)
'''

app = Flask(__name__)

# get columns from glossary so requests return relevant fields only
COLUMNS = ["L_ListingID", "L_City", "L_Keyword2", "LM_Dec_3", "LM_Int2_3", "L_SystemPrice", "L_Status"]
COLUMNS_SQL = ", ".join(COLUMNS)

def get_sql_connection():
    return pymysql.connect(
        # env variables from tf file
        host=os.environ["DB_HOST"],
        user=os.environ["DB_USER"],
        # pw is stored in AWS Secrets Manager and injected into the container by ECS
        password=os.environ["DB_PASSWORD"],
        database=os.environ["DB_NAME"],
        cursorclass=pymysql.cursors.DictCursor,
        connect_timeout=5,
    )

def run_query(sql, params=()):
    conn = get_sql_connection()
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            return cur.fetchall()
    finally:
        conn.close()

def load_properties(city=None):
    '''
    connects to the database and runs a query to get properties
    filter & limit in sql (using the L_City index) instead of python scanning every row
    '''
    if city:
        return run_query(
            f"SELECT {COLUMNS_SQL} FROM rets_property WHERE L_City = %s LIMIT 50",
            (city,),
        )
    return run_query(f"SELECT {COLUMNS_SQL} FROM rets_property LIMIT 50")

def load_property(listing_id):
    # L_ListingID is the primary key, so this lookup is indexed automatically
    rows = run_query(
        f"SELECT {COLUMNS_SQL} FROM rets_property WHERE L_ListingID = %s",
        (listing_id,),
    )
    return rows[0] if rows else None

@app.errorhandler(pymysql.MySQLError)
def database_error(e):
    # if the database is unreachable, say so and log the cause
    app.logger.error("Database error: %s", e)
    return jsonify(error="database unavailable"), 503

@app.route("/health")
def health():
    return jsonify({"status": "ok", "version": "2.2"})

@app.route("/properties")
def list_properties():
    return jsonify(load_properties(request.args.get("city")))

@app.route("/properties/<listing_id>")
def get_property(listing_id):
    match = load_property(listing_id)
    if not match:
        return jsonify(error="not found"), 404
    return jsonify(match)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)