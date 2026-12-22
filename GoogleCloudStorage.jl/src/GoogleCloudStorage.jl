module GoogleCloudStorage

using HTTP
using JSON
using URIs

import GoogleAuth
import GoogleApiCore

export Client, Bucket, Object
export list_buckets, get_bucket, create_bucket, delete_bucket
export list_objects, get_object, download_object, download_object_parallel, upload_object, delete_object

include("client.jl")
include("buckets.jl")
include("objects.jl")

end # module GoogleCloudStorage
