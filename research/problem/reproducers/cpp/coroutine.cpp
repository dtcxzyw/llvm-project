/* 5.6/23: coroutine frame selection depends on lifetime.end presence. */
struct Buffer {
  Buffer();
  ~Buffer();
  char data[64];
};
struct Task {
  struct promise_type {
    Task get_return_object();
    void return_void();
    void unhandled_exception();
    static void *operator new(unsigned long);
    struct final_awaiter {
      bool await_ready() noexcept;
      void await_suspend(void *) noexcept;
      void await_resume() noexcept;
    };
    final_awaiter final_suspend() noexcept;
  };
};
Task FooBar(int mode) {
  Buffer b;
  if (mode)
    co_await 1;
  co_return;
}
