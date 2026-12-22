module GoogleBigQuery

using Arrow
using Base64
using Dates
using HTTP
using JSON
using Tables

import GoogleAuth
import GoogleApiCore

export BQClient, BQJob, query, query_pages, dry_run, get_job
export insert_rows, load_table, load_table_from_uri
export Dataset, list_datasets, get_dataset, create_dataset, delete_dataset
export Table, TableFieldSchema, list_tables, get_table, create_table, delete_table

include("results.jl")
include("client.jl")
include("params.jl")
include("jobs.jl")
include("datasets.jl")
include("tables.jl")
include("load.jl")

end # module GoogleBigQuery
