use cel::{
    Context as CelContext, ExecutionError as CelExecutionError, FunctionContext, ParseErrors,
    Program as CelProgram, ResolveResult, Value as CelValue,
};
use magnus::block::Proc;
use magnus::prelude::*;
use magnus::rb_sys::AsRawValue;
use magnus::typed_data::Obj;
use magnus::value::BoxValue;
use magnus::{function, method, Error, IntoValue, RHash, RString, Ruby, TryConvert, Value};
use rb_sys::{rb_thread_call_with_gvl, rb_thread_call_without_gvl};
use std::collections::HashMap;
use std::ffi::c_void;
use std::panic::{self, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

mod errors {
    use magnus::prelude::*;
    use magnus::{Error, ExceptionClass, RModule, Ruby};

    pub fn define(ruby: &Ruby, module: &RModule) -> Result<(), Error> {
        let standard = ruby.exception_standard_error();
        let base = module.define_error("Error", standard)?;
        module.define_error("ParseError", base)?;
        module.define_error("ExecutionError", base)?;
        module.define_error("TypeError", base)?;
        Ok(())
    }

    fn error(class: &str, msg: impl Into<String>) -> Error {
        let ruby = Ruby::get().expect("ruby runtime");
        let class = ruby
            .class_object()
            .const_get::<_, RModule>("CEL")
            .and_then(|module| module.const_get::<_, ExceptionClass>(class))
            .unwrap_or_else(|_| ruby.exception_runtime_error());
        Error::new(class, msg.into())
    }

    pub fn parse(msg: impl Into<String>) -> Error {
        error("ParseError", msg)
    }

    pub fn execution(msg: impl Into<String>) -> Error {
        error("ExecutionError", msg)
    }

    pub fn ty(msg: impl Into<String>) -> Error {
        error("TypeError", msg)
    }
}

fn without_gvl<F, T>(f: F) -> Result<T, Error>
where
    F: FnOnce() -> T,
    T: Send,
{
    struct State<F, T>
    where
        F: FnOnce() -> T,
        T: Send,
    {
        f: Option<F>,
        result: Option<T>,
    }

    unsafe extern "C" fn call<F, T>(ptr: *mut c_void) -> *mut c_void
    where
        F: FnOnce() -> T,
        T: Send,
    {
        let state = &mut *(ptr as *mut State<F, T>);
        let fun = state.f.take().expect("closure missing");
        state.result = Some(fun());
        std::ptr::null_mut()
    }

    let mut state = State {
        f: Some(f),
        result: None,
    };

    // Ruby can raise an interrupt while reacquiring the GVL. Catch its longjmp
    // here so the caller's Rust-owned execution context and GC roots are dropped.
    magnus::rb_sys::protect(|| unsafe {
        rb_thread_call_without_gvl(
            Some(call::<F, T>),
            &mut state as *mut _ as *mut c_void,
            None,
            std::ptr::null_mut(),
        );
        Ruby::get().expect("ruby runtime").qnil().as_raw()
    })?;

    Ok(state.result.expect("result missing"))
}

fn with_gvl<F, T>(f: F) -> T
where
    F: FnOnce() -> T,
{
    struct State<F, T>
    where
        F: FnOnce() -> T,
    {
        f: Option<F>,
        result: Option<T>,
    }

    unsafe extern "C" fn call<F, T>(ptr: *mut c_void) -> *mut c_void
    where
        F: FnOnce() -> T,
    {
        let state = &mut *(ptr as *mut State<F, T>);
        let fun = state.f.take().expect("closure missing");
        state.result = Some(fun());
        std::ptr::null_mut()
    }

    let mut state = State {
        f: Some(f),
        result: None,
    };
    unsafe {
        rb_thread_call_with_gvl(Some(call::<F, T>), &mut state as *mut _ as *mut c_void);
    }
    state.result.expect("result missing")
}

#[derive(Clone)]
struct CallbackFunction {
    proc: Proc,
}
unsafe impl Send for CallbackFunction {}
unsafe impl Sync for CallbackFunction {}

#[derive(Default, magnus::TypedData)]
#[magnus(class = "CEL::Context", free_immediately, size, mark)]
struct ContextWrap {
    use_empty: bool,
    variables: Mutex<HashMap<String, CelValue>>,
    functions: Mutex<HashMap<String, Arc<CallbackFunction>>>,
}

impl magnus::DataTypeFunctions for ContextWrap {
    fn mark(&self, marker: &magnus::gc::Marker) {
        for callback in self.functions.lock().unwrap().values() {
            // Non-movable marking also pins the Proc during Ruby compaction.
            marker.mark(callback.proc);
        }
    }
}

#[magnus::wrap(class = "CEL::Program", free_immediately, size)]
struct ProgramWrap {
    inner: CelProgram,
    env: Arc<cel::Env>,
}

#[derive(Default)]
#[magnus::wrap(class = "CEL::CancellationToken", free_immediately, size)]
struct CancellationTokenWrap {
    cancelled: AtomicBool,
}

impl CancellationTokenWrap {
    fn new() -> Self {
        Self::default()
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
    }
}

#[derive(Default)]
#[magnus::wrap(class = "CEL::Metrics", free_immediately, size)]
struct MetricsWrap {
    compile_elapsed: Mutex<Option<Duration>>,
    evaluation_elapsed: Mutex<Option<Duration>>,
}

impl MetricsWrap {
    fn new() -> Self {
        Self::default()
    }

    fn compile_elapsed(&self) -> Option<f64> {
        self.compile_elapsed
            .lock()
            .unwrap()
            .map(|e| e.as_secs_f64())
    }

    fn evaluation_elapsed(&self) -> Option<f64> {
        self.evaluation_elapsed
            .lock()
            .unwrap()
            .map(|e| e.as_secs_f64())
    }
}

#[derive(Clone)]
#[magnus::wrap(class = "CEL::Duration", free_immediately, size)]
struct DurationWrap {
    inner: chrono::Duration,
}

fn ruby_to_cel_value(value: Value) -> Result<CelValue, Error> {
    let ruby = Ruby::get().expect("ruby runtime");

    if value.is_nil() {
        return Ok(CelValue::Null);
    }
    if value.is_kind_of(ruby.class_true_class()) || value.is_kind_of(ruby.class_false_class()) {
        return Ok(CelValue::Bool(<bool as TryConvert>::try_convert(value)?));
    }
    if value.is_kind_of(ruby.class_integer()) {
        return Ok(CelValue::Int(<i64 as TryConvert>::try_convert(value)?));
    }
    if value.is_kind_of(ruby.class_float()) {
        return Ok(CelValue::Float(<f64 as TryConvert>::try_convert(value)?));
    }
    if value.is_kind_of(ruby.class_string()) {
        let string = <RString as TryConvert>::try_convert(value)?;
        if string.enc_get() == ruby.ascii8bit_encindex() {
            return Ok(CelValue::Bytes(Arc::new(unsafe {
                string.as_slice().to_vec()
            })));
        }

        return Ok(CelValue::String(Arc::new(
            <String as TryConvert>::try_convert(value)?,
        )));
    }
    if value.is_kind_of(ruby.class_symbol()) {
        let sym = <magnus::Symbol as TryConvert>::try_convert(value)?;
        return Ok(CelValue::String(Arc::new(sym.name()?.to_string())));
    }
    if value.is_kind_of(ruby.class_time()) {
        return Ok(CelValue::Timestamp(
            <chrono::DateTime<chrono::FixedOffset> as TryConvert>::try_convert(value)?,
        ));
    }
    if let Ok(duration) = <Obj<DurationWrap> as TryConvert>::try_convert(value) {
        return Ok(CelValue::Duration(duration.inner));
    }
    if value.is_kind_of(ruby.class_array()) {
        let array = <magnus::RArray as TryConvert>::try_convert(value)?;
        let mut out = Vec::with_capacity(array.len());
        for element in array.into_iter() {
            out.push(ruby_to_cel_value(element)?);
        }
        return Ok(CelValue::List(Arc::new(out)));
    }
    if value.is_kind_of(ruby.class_hash()) {
        let hash = <RHash as TryConvert>::try_convert(value)?;
        let mut out = HashMap::new();
        hash.foreach(|k: Value, v: Value| {
            let key = if let Ok(s) = <String as TryConvert>::try_convert(k) {
                cel::objects::Key::from(s)
            } else if let Ok(sym) = <magnus::Symbol as TryConvert>::try_convert(k) {
                cel::objects::Key::from(sym.name()?.to_string())
            } else if let Ok(i) = <i64 as TryConvert>::try_convert(k) {
                cel::objects::Key::from(i)
            } else if let Ok(b) = <bool as TryConvert>::try_convert(k) {
                cel::objects::Key::from(b)
            } else {
                return Err(errors::ty(
                    "Hash keys must be String/Symbol/Integer/Boolean",
                ));
            };
            out.insert(key, ruby_to_cel_value(v)?);
            Ok(magnus::r_hash::ForEach::Continue)
        })?;
        return Ok(CelValue::Map(cel::objects::Map { map: Arc::new(out) }));
    }

    Err(errors::ty("Unsupported Ruby type"))
}

fn cel_to_ruby(ruby: &Ruby, value: &CelValue) -> Result<Value, Error> {
    Ok(match value {
        CelValue::Int(v) => (*v).into_value_with(ruby),
        CelValue::UInt(v) => (*v).into_value_with(ruby),
        CelValue::Float(v) => (*v).into_value_with(ruby),
        CelValue::String(v) => v.to_string().into_value_with(ruby),
        CelValue::Bytes(v) => ruby
            .enc_str_new(v.as_slice(), ruby.ascii8bit_encoding())
            .into_value_with(ruby),
        CelValue::Bool(v) => (*v).into_value_with(ruby),
        CelValue::Duration(v) => ruby
            .obj_wrap(DurationWrap { inner: *v })
            .into_value_with(ruby),
        CelValue::Timestamp(v) => (*v).into_value_with(ruby),
        CelValue::Null => ruby.qnil().as_value(),
        CelValue::List(v) => {
            let ary = ruby.ary_new();
            for element in v.iter() {
                ary.push(cel_to_ruby(ruby, element)?)?;
            }
            ary.into_value_with(ruby)
        }
        CelValue::Map(v) => {
            let hash = ruby.hash_new();
            for (k, val) in v.map.iter() {
                let key: Value = match k {
                    cel::objects::Key::Int(i) => (*i).into_value_with(ruby),
                    cel::objects::Key::Uint(u) => (*u).into_value_with(ruby),
                    cel::objects::Key::Bool(b) => (*b).into_value_with(ruby),
                    cel::objects::Key::String(s) => s.to_string().into_value_with(ruby),
                };
                hash.aset(key, cel_to_ruby(ruby, val)?)?;
            }
            hash.into_value_with(ruby)
        }
        _ => {
            return Err(errors::ty(format!(
                "Unsupported CEL value variant: {value:?}"
            )))
        }
    })
}

impl DurationWrap {
    const NANOS_PER_SECOND: i128 = 1_000_000_000;

    // https://github.com/cel-rust/cel-rust/blob/v0.16.0/src/common/types/duration.rs
    const MAX_NANOSECONDS: i128 = 315_576_000_000_999_999_999;
    const MIN_NANOSECONDS: i128 = -Self::MAX_NANOSECONDS;

    // CEL's exact maximum rounds up to this first invalid whole second in f64.
    const MAX_ABS_SECONDS_EXCLUSIVE: f64 =
        (Self::MAX_NANOSECONDS / Self::NANOS_PER_SECOND + 1) as f64;

    fn new(seconds: f64) -> Result<Self, Error> {
        if !seconds.is_finite() {
            return Err(errors::ty("Duration seconds must be finite"));
        }

        if seconds.abs() >= Self::MAX_ABS_SECONDS_EXCLUSIVE {
            return Err(errors::ty("Duration is out of range"));
        }

        Ok(Self {
            inner: chrono::Duration::seconds(seconds.trunc() as i64)
                + chrono::Duration::nanoseconds(
                    (seconds.fract() * Self::NANOS_PER_SECOND as f64).round() as i64,
                ),
        })
    }

    fn total_seconds(&self) -> f64 {
        self.inner.num_seconds() as f64
            + self.inner.subsec_nanos() as f64 / Self::NANOS_PER_SECOND as f64
    }

    fn to_s(&self) -> String {
        format!("{}s", self.total_seconds())
    }

    fn inspect(&self) -> String {
        format!("#<CEL::Duration {}>", self.to_s())
    }

    fn eq(&self, other: Obj<DurationWrap>) -> bool {
        self.inner == other.inner
    }
}

impl ContextWrap {
    fn new(empty: bool) -> Self {
        Self {
            use_empty: empty,
            variables: Mutex::new(HashMap::new()),
            functions: Mutex::new(HashMap::new()),
        }
    }

    fn add_variable(&self, name: String, value: Value) -> Result<(), Error> {
        self.variables
            .lock()
            .unwrap()
            .insert(name, ruby_to_cel_value(value)?);
        Ok(())
    }

    fn add_function(&self, name: String, proc: Proc) {
        self.functions
            .lock()
            .unwrap()
            .insert(name, Arc::new(CallbackFunction { proc }));
    }

    fn build_context<'v>(&self, env: Arc<cel::Env>) -> Result<CelContext<'v, 'v>, Error> {
        let mut ctx = if self.use_empty {
            let mut empty_env = cel::Env::default();
            empty_env.set_options(env.options().clone());
            CelContext::with_env(Arc::new(empty_env))
        } else {
            let mut ctx = CelContext::with_env(env);
            ctx.add_function("max", cel::functions::max)
                .map_err(|e| errors::execution(e.to_string()))?;
            ctx.add_function("min", cel::functions::min)
                .map_err(|e| errors::execution(e.to_string()))?;
            ctx
        };

        for (name, value) in self.variables.lock().unwrap().iter() {
            ctx.add_variable_from_value(name.as_str(), value.clone());
        }

        for (name, callback) in self.functions.lock().unwrap().iter() {
            let callback = callback.clone();
            ctx.add_function(
                name,
                move |ftx: &FunctionContext,
                      cel::extractors::Arguments(args): cel::extractors::Arguments|
                      -> ResolveResult {
                    let callback = callback.clone();
                    let this = ftx
                        .this
                        .as_ref()
                        .map(|value| CelValue::try_from(value.as_ref()))
                        .transpose()?;
                    let args = args.clone();

                    with_gvl(|| {
                        let ruby = Ruby::get().expect("ruby runtime");
                        let mut ruby_args = Vec::new();

                        if let Some(target) = this {
                            ruby_args.push(cel_to_ruby(&ruby, &target).map_err(|e| {
                                CelExecutionError::function_error(ftx.name, e.to_string())
                            })?);
                        }

                        for arg in args.iter() {
                            ruby_args.push(cel_to_ruby(&ruby, arg).map_err(|e| {
                                CelExecutionError::function_error(ftx.name, e.to_string())
                            })?);
                        }

                        let proc_result =
                            callback.proc.call(ruby_args.as_slice()).map_err(|e| {
                                CelExecutionError::function_error(
                                    ftx.name,
                                    format!("Ruby callback error: {e}"),
                                )
                            })?;

                        ruby_to_cel_value(proc_result)
                            .map_err(|e| CelExecutionError::function_error(ftx.name, e.to_string()))
                    })
                },
            )
            .map_err(|e| errors::execution(e.to_string()))?;
        }

        Ok(ctx)
    }
}

impl ProgramWrap {
    fn compile(
        source: String,
        extensions: Vec<String>,
        max_iterations: u64,
        metrics: Option<Obj<MetricsWrap>>,
    ) -> Result<Self, Error> {
        let ruby = Ruby::get().expect("ruby runtime");
        let started = Instant::now();
        let mut env = cel::Env::stdlib();
        env.set_options(cel::RuntimeOptions::default().with_max_iterations(max_iterations));
        for name in extensions {
            let extension = match name.as_str() {
                "strings" => cel::extensions::strings,
                "lists" => cel::extensions::lists,
                "math" => cel::extensions::math,
                "encoders" => cel::extensions::encoders,
                "sets" => cel::extensions::sets,
                _ => {
                    return Err(Error::new(
                        ruby.exception_arg_error(),
                        format!("Unknown CEL extension: {name}"),
                    ))
                }
            };
            env.add_extension(extension)
                .map_err(|e| Error::new(ruby.exception_arg_error(), e.to_string()))?;
        }
        let env = Arc::new(env);
        let compiled = env.compile(&source);
        if let Some(metrics) = &metrics {
            *metrics.compile_elapsed.lock().unwrap() = Some(started.elapsed());
        }
        compiled
            .map(|inner| Self { inner, env })
            .map_err(|e: ParseErrors| errors::parse(e.to_string()))
    }

    fn execute(
        &self,
        timeout: Option<f64>,
        interrupt: Option<Obj<CancellationTokenWrap>>,
        metrics: Option<Obj<MetricsWrap>>,
    ) -> Result<Value, Error> {
        self.execute_with_context(&ContextWrap::new(false), timeout, interrupt, metrics)
    }

    fn execute_with_context(
        &self,
        context: &ContextWrap,
        timeout: Option<f64>,
        interrupt: Option<Obj<CancellationTokenWrap>>,
        metrics: Option<Obj<MetricsWrap>>,
    ) -> Result<Value, Error> {
        let ruby = Ruby::get().expect("ruby runtime");
        let timeout = timeout
            .map(|seconds| {
                Duration::try_from_secs_f64(seconds).map_err(|_| {
                    Error::new(
                        ruby.exception_arg_error(),
                        "timeout must be finite, non-negative seconds within range",
                    )
                })
            })
            .transpose()?;
        let deadline = timeout.map(cel::Deadline::after);
        let cancelled = interrupt.as_ref().map(|token| &token.cancelled);
        let signal = || {
            cancelled.is_some_and(|flag| flag.load(Ordering::Relaxed))
                || deadline.is_some_and(|deadline| cel::Interrupt::is_interrupted(&deadline))
        };
        // Root and pin this run's callbacks before releasing the GVL. A registration
        // can be replaced while execution is in flight, including from a callback.
        // These roots are dropped with the GVL held, on both success and error.
        let callbacks: Vec<_> = context
            .functions
            .lock()
            .unwrap()
            .values()
            .map(|callback| callback.proc)
            .collect();
        // Registering a root can trigger GC, whose mark hook locks functions again.
        let _callbacks: Vec<_> = callbacks.into_iter().map(BoxValue::new).collect();
        let mut ctx = context.build_context(self.env.clone())?;
        if timeout.is_some() || cancelled.is_some() {
            ctx.set_interrupt(&signal);
        }

        // Time only the interpreter run, stopping before the GVL is reacquired. Keep the
        // reading outside the result so a Ruby interrupt raised on reacquisition still reports it.
        let mut elapsed = None;
        let run = || {
            let started = Instant::now();
            let result = self.inner.execute(&ctx);
            elapsed = Some(started.elapsed());
            result
        };
        let result = panic::catch_unwind(AssertUnwindSafe(|| without_gvl(run)));
        if let (Some(metrics), Some(elapsed)) = (&metrics, elapsed) {
            *metrics.evaluation_elapsed.lock().unwrap() = Some(elapsed);
        }
        let result = result.map_err(|_| errors::execution("CEL execution panicked"))??;

        result
            .map_err(|e| errors::execution(e.to_string()))
            .and_then(|value| cel_to_ruby(&ruby, &value))
    }

    fn references(&self) -> Result<RHash, Error> {
        let ruby = Ruby::get().expect("ruby runtime");
        let refs = self.inner.references();

        let vars = ruby.ary_new();
        for var in refs.variables() {
            vars.push(var)?;
        }

        let funcs = ruby.ary_new();
        for func in refs.functions() {
            funcs.push(func)?;
        }

        let out = ruby.hash_new();
        out.aset("variables", vars)?;
        out.aset("functions", funcs)?;
        Ok(out)
    }

    fn expression(&self) -> String {
        format!("{:?}", self.inner.expression())
    }
}

#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    let module = ruby.define_module("CEL")?;
    errors::define(ruby, &module)?;

    let token_class = module.define_class("CancellationToken", ruby.class_object())?;
    token_class.define_singleton_method("new", function!(CancellationTokenWrap::new, 0))?;
    token_class.define_method("cancel!", method!(CancellationTokenWrap::cancel, 0))?;
    token_class.define_method(
        "cancelled?",
        method!(CancellationTokenWrap::is_cancelled, 0),
    )?;

    let metrics_class = module.define_class("Metrics", ruby.class_object())?;
    metrics_class.define_singleton_method("new", function!(MetricsWrap::new, 0))?;
    metrics_class.define_method("compile_elapsed", method!(MetricsWrap::compile_elapsed, 0))?;
    metrics_class.define_method(
        "evaluation_elapsed",
        method!(MetricsWrap::evaluation_elapsed, 0),
    )?;

    let context_class = module.define_class("Context", ruby.class_object())?;
    context_class.define_singleton_method("new", function!(ContextWrap::new, 1))?;
    context_class.define_method("add_variable", method!(ContextWrap::add_variable, 2))?;
    context_class.define_method("[]=", method!(ContextWrap::add_variable, 2))?;
    context_class.define_method("add_function", method!(ContextWrap::add_function, 2))?;

    let duration_class = module.define_class("Duration", ruby.class_object())?;
    duration_class.const_set("MAX_NANOSECONDS", DurationWrap::MAX_NANOSECONDS)?;
    duration_class.const_set("MIN_NANOSECONDS", DurationWrap::MIN_NANOSECONDS)?;
    duration_class.define_singleton_method("new", function!(DurationWrap::new, 1))?;
    duration_class.define_method("total_seconds", method!(DurationWrap::total_seconds, 0))?;
    duration_class.define_method("to_f", method!(DurationWrap::total_seconds, 0))?;
    duration_class.define_method("to_s", method!(DurationWrap::to_s, 0))?;
    duration_class.define_method("inspect", method!(DurationWrap::inspect, 0))?;
    duration_class.define_method("==", method!(DurationWrap::eq, 1))?;

    let program_class = module.define_class("Program", ruby.class_object())?;
    program_class.define_singleton_method("compile", function!(ProgramWrap::compile, 4))?;
    program_class.define_method("execute", method!(ProgramWrap::execute, 3))?;
    program_class.define_method(
        "execute_with_context",
        method!(ProgramWrap::execute_with_context, 4),
    )?;
    program_class.define_method("references", method!(ProgramWrap::references, 0))?;
    program_class.define_method("expression", method!(ProgramWrap::expression, 0))?;

    Ok(())
}
