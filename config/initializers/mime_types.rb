# Be sure to restart your server when you modify this file.

# Register the Markdown MIME type so controllers can `respond_to :md` and
# `send_data` can stamp the correct Content-Type header on exported transcripts.
Mime::Type.register "text/markdown", :md unless Mime::Type.lookup_by_extension(:md)
