import { useNavigate, useParams } from 'react-router-dom'
import { motion } from 'framer-motion'
import { ArrowLeft, Router as IcoRouter } from 'lucide-react'
import { PageTitle } from '../../components/nms/NmsUi'
import { OntHealthPanel, useOntHealth } from '../../components/nms/OntHealthPanel'

/** Full page for one ONT (/nms/onts/:oltId/:ontId); the panel is shared with the subscriber details popup. */
export default function NmsOntDetail() {
  const { oltId = '', ontId = '' } = useParams()
  const nav = useNavigate()
  const o = useOntHealth(oltId, ontId).data
  const goBack = () => (window.history.length > 1 ? nav(-1) : nav('/nms/registered-onts'))

  return (
    <div className="space-y-6">
      <PageTitle
        title={o ? `${o.frame}/${o.slot}/${o.pon_port}:${o.ont_id}` : 'ONT'}
        subtitle={
          o ? (
            <span className="flex flex-wrap items-center gap-x-2">
              <span className="font-mono">{o.serial_number}</span>
              {o.customer_username && <span>• {o.customer_username}</span>}
              <span>• {o.olt_name}</span>
            </span>
          ) : undefined
        }
        icon={<IcoRouter size={22} className="text-primary" />}
        action={
          <motion.button
            whileTap={{ scale: 0.95 }}
            type="button"
            className="btn-secondary py-2 px-3.5 rounded-xl font-bold flex items-center gap-1.5 text-xs sm:text-sm shadow-sm cursor-pointer"
            onClick={goBack}
          >
            <ArrowLeft size={16} /> Back
          </motion.button>
        }
      />
      <OntHealthPanel oltId={oltId} ontId={ontId} />
    </div>
  )
}
