module Garnet::Editor
  # Lets a reference field in any mode ask for an asset, and a library mode
  # (such as Assets) answer it: the field opens a request, the editor
  # switches to the mode that `#provider` names, the user chooses an asset
  # there, and the field receives it as the editor switches back.
  #
  # ```
  # # A reference field, in any mode:
  # context.pick_asset("Mesh of crate", kinds: ["model"]) { |reference| set_mesh(reference) }
  #
  # # The library mode, while `context.asset_picker.pending` is set:
  # context.choose_asset("props/crate.glb")
  # ```
  #
  # One request is open at a time; a new one replaces it. Its state is
  # pulled: views compare `#revision` with what they last showed. One picker
  # belongs to each editor window, through its `Context`.
  class AssetPicker
    # An open request for an asset: what it is for, the asset kinds it
    # accepts (any, when nil) and the mode that asked.
    class Request
      getter id : UInt64
      getter label : String
      getter kinds : Array(String)?
      getter origin : String?

      def initialize(@id : UInt64, @label : String, @kinds : Array(String)?, @origin : String?,
                     @choose : Proc(String, Nil))
      end

      # Whether an asset of *kind* answers the request.
      def accepts?(kind : String) : Bool
        @kinds.nil? || @kinds.try(&.includes?(kind)) || false
      end

      protected def choose(reference : String) : Nil
        @choose.call(reference)
      end
    end

    # The mode that shows requests, if one registered itself.
    property provider : String?
    # The open request, if any.
    getter pending : Request?
    # Advances whenever a request opens, is answered or is cancelled.
    getter revision = 0_u64
    @next_id = 0_u64

    # Opens a request, replacing any open one, and returns it. *choose*
    # receives the chosen asset reference.
    def request(label : String, *, kinds : Enumerable(String)? = nil, origin : String? = nil,
                &choose : String -> Nil) : Request
      @next_id &+= 1
      @revision &+= 1
      @pending = Request.new(@next_id, label, kinds.try(&.to_a), origin, choose)
    end

    # Answers the open request with *reference* of asset kind *kind* and
    # closes it. Returns the request, or nil when none is open. Raises
    # `ArgumentError` when the request doesn't accept *kind*, leaving it open.
    def choose(reference : String, kind : String) : Request?
      request = @pending || return
      unless request.accepts?(kind)
        raise ArgumentError.new("#{request.label} needs #{request.kinds.try(&.join(" or "))}, not #{kind}")
      end
      @pending = nil
      @revision &+= 1
      request.choose(reference)
      request
    end

    # Closes the open request without an answer. Returns it, if any.
    def cancel : Request?
      request = @pending || return
      @pending = nil
      @revision &+= 1
      request
    end
  end
end
