import { useRef, useState } from 'react';
import { Alert, Button, Stack } from '@mui/material';
import { SaveButton, SimpleForm, Toolbar } from 'react-admin';

const emptyRecord = {};

export function writeResultUnknown(error) {
  return error?.status === 0 || (error?.status === 503
    && ['KNOWLEDGE_STORAGE', 'PERSONALITY_UNAVAILABLE'].includes(error.code));
}

export function submitKey(values, previous) {
  const signature = JSON.stringify(values, (name, value) => {
    if (name === 'rawFile') return [value.name, value.size, value.type, value.lastModified];
    if (name === 'src' && typeof value === 'string' && value.startsWith('blob:')) return undefined;
    return value;
  });
  const file = values.file?.rawFile;
  if (previous?.signature === signature && previous.file === file) return previous;
  return { signature, file, key: crypto.randomUUID() };
}

export function ManagedForm({ children, defaults, send, accepted, label = '保存', disabled = false, allowPristine = false, replayable = false, reconcile }) {
  const retained = useRef();
  const submitting = useRef(false);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(null);
  const unknown = writeResultUnknown(error) || (replayable && error?.status >= 500);
  const blocked = disabled || pending || (!replayable && unknown) || Boolean(reconcile && error?.status === 409);
  const submit = async (values) => {
    if (blocked || submitting.current) return;
    retained.current = submitKey(values, retained.current);
    submitting.current = true;
    setPending(true);
    setError(null);
    try {
      const result = await send(values, retained.current.key);
      retained.current = undefined;
      accepted(result);
    } catch (failure) {
      setError(failure);
      return failure.body?.errors;
    } finally {
      submitting.current = false;
      setPending(false);
    }
  };

  return (
    <SimpleForm record={emptyRecord} defaultValues={defaults} onSubmit={submit} warnWhenUnsavedChanges
      toolbar={<Toolbar><SaveButton label={label} alwaysEnable={allowPristine && !blocked}
        disabled={blocked || undefined} /></Toolbar>}>
      {error && <Alert severity="error" sx={{ width: '100%' }} action={reconcile && (unknown || error.status === 409) && (
        <Button color="inherit" onClick={async () => {
          try { await reconcile(); setError(null); }
          catch { /* The current record query reports its read-back error. */ }
        }}>读取最新记录</Button>
      )}>
        {unknown
          ? replayable ? '提交结果待确认。保持当前输入并重试可恢复原请求。' : '提交结果待确认。请先读取最新记录核对。'
          : error.message}
      </Alert>}
      {children}
    </SimpleForm>
  );
}

export function ActionFeedback({ error, success, retryRead, unknown = error?.status === 0 }) {
  return (
    <Stack spacing={1} aria-live="polite">
      {success && <Alert severity="success">{success}</Alert>}
      {error && <Alert severity="error" action={retryRead && <Button color="inherit" onClick={retryRead}>核对状态</Button>}>
        {unknown ? '请求结果待确认，请先核对状态。' : error.message}
      </Alert>}
    </Stack>
  );
}
