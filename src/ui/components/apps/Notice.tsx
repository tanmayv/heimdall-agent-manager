import { Alert, type AlertProps } from './ui';

/** `Alert` with ink text: tone-coloured text on its tint is hard to read in light themes. */
export function Notice({ title, children, ...rest }: AlertProps) {
  return (
    <Alert {...rest} title={title ? <span className="text-primary">{title}</span> : undefined}>
      {children ? <div className="text-primary">{children}</div> : null}
    </Alert>
  );
}
