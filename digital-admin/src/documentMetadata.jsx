import { Autocomplete, TextField } from '@mui/material';
import { SelectInput, useInput } from 'react-admin';

export const studyStates = { not_started: '没学', in_progress: '在学', completed: '已学' };
export const studyChoices = Object.entries(studyStates).map(([id, name]) => ({ id, name }));

function validateTags(tags = []) {
  if (tags.length > 10 || tags.some((tag) => [...tag].length > 40)) {
    return '最多填写 10 个标签，每项不超过 40 字';
  }
}

export function DocumentMetadataInputs() {
  const { field, fieldState } = useInput({ source: 'tags', defaultValue: [], validate: validateTags });
  return <>
    <Autocomplete multiple freeSolo options={[]} value={field.value ?? []} fullWidth
      clearText="清空标签" closeText="关闭" openText="展开" noOptionsText="暂无建议"
      onBlur={field.onBlur} onChange={(_, tags) => field.onChange([...new Set(tags.map((tag) => tag.trim()).filter(Boolean))])}
      renderInput={(params) => <TextField {...params} label="标签" inputRef={field.ref}
        error={Boolean(fieldState.error)} helperText={fieldState.error?.message ?? '输入后按回车添加标签'} />} />
    <SelectInput source="learning_status" label="学习状态" choices={studyChoices} />
  </>;
}
