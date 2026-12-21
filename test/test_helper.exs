ExUnit.start(exclude: [:langfuse_live])

Mox.defmock(Langfuse.HTTPMock, for: Langfuse.HTTPBehaviour)
