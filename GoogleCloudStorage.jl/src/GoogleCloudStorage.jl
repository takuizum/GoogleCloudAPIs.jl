module GoogleCloudStorage

using HTTP
using JSON
using URIs

import GoogleAuth
import GoogleApiCore

export Client, Bucket, Object
export list_buckets, get_bucket, create_bucket, delete_bucket
export list_objects, get_object, download_object, upload_object, delete_object
export upload_object_resumable, object_exists, copy_object, compose_objects, patch_object

include("client.jl")
include("buckets.jl")
include("objects.jl")

end # module GoogleCloudStorage
