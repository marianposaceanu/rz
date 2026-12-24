module RZ::Native
  ffi_func :rz_executable, [], :str
  ffi_func :rz_columns, [:int], :int
  ffi_func :wcwidth, [:int], :int
  ffi_func :rz_compress, [:str, :str], :int
  ffi_func :rz_replay, [:str, :int], :int
end
